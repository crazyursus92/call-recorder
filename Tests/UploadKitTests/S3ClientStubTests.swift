import Foundation
import XCTest
@testable import UploadKit

/// Заглушка URLSession: canned-ответы без сети.
final class StubURLProtocol: URLProtocol {
    struct Stub {
        var status: Int = 200
        var headers: [String: String] = [:]
        var body: Data = Data()
        var error: Error?
    }

    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> Stub)?
    static var handler: ((URLRequest) -> Stub)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let stub = Self.handler?(request) ?? Stub()
        if let error = stub.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: stub.status,
                                   httpVersion: "HTTP/1.1", headerFields: stub.headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class S3ClientStubTests: XCTestCase {
    override func tearDown() {
        StubURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeClient() -> URLSessionS3Client {
        URLSessionS3Client(protocolClasses: [StubURLProtocol.self])
    }

    private func complete(client: URLSessionS3Client) async throws -> String {
        try await client.completeMultipartUpload(key: "k", uploadId: "u",
                                                 parts: [UploadedPart(number: 1, etag: "\"e1\"")],
                                                 config: testConfig(), credentials: testCredentials())
    }

    func testComplete200WithErrorBodyIsRetryableError() async throws {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.Stub(status: 200, headers: ["ETag": "\"looks-ok\""],
                                 body: Data("<Error><Code>InternalError</Code><Message>We encountered an internal error.</Message></Error>".utf8))
        }
        do {
            _ = try await complete(client: makeClient())
            XCTFail("200 с <Error> в теле не должен считаться успехом")
        } catch let e as S3Error {
            XCTAssertEqual(e.statusCode, 200)
            XCTAssertEqual(e.code, "InternalError")
            XCTAssertTrue(e.isRetryable)
        }
    }

    func testComplete200WithoutETagIsError() async throws {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.Stub(status: 200,
                                 body: Data("<CompleteMultipartUploadResult><Bucket>b</Bucket><Key>k</Key></CompleteMultipartUploadResult>".utf8))
        }
        do {
            _ = try await complete(client: makeClient())
            XCTFail("Complete без ETag не должен считаться успехом")
        } catch let e as S3Error {
            XCTAssertEqual(e.statusCode, 200)
            XCTAssertEqual(e.code, "MissingETag")
            XCTAssertTrue(e.isRetryable)
        }
    }

    func testCompleteETagFromBodyFallback() async throws {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.Stub(status: 200,
                                 body: Data("<CompleteMultipartUploadResult><ETag>\"abc-1\"</ETag></CompleteMultipartUploadResult>".utf8))
        }
        let tag = try await complete(client: makeClient())
        XCTAssertEqual(tag, "\"abc-1\"")
    }

    func testUploadPartEmptyETagIsError() async throws {
        StubURLProtocol.handler = { _ in StubURLProtocol.Stub(status: 200) }
        do {
            _ = try await makeClient().uploadPart(key: "k", uploadId: "u", partNumber: 1,
                                                  body: Data("x".utf8),
                                                  config: testConfig(), credentials: testCredentials())
            XCTFail("пустой ETag части — ошибка")
        } catch let e as S3Error {
            XCTAssertEqual(e.code, "MissingETag")
            XCTAssertTrue(e.isRetryable)
        }
    }

    func testPutObjectEmptyETagIsError() async throws {
        StubURLProtocol.handler = { _ in StubURLProtocol.Stub(status: 200) }
        do {
            _ = try await makeClient().putObject(key: "k", body: Data("x".utf8), contentType: nil,
                                                 config: testConfig(), credentials: testCredentials())
            XCTFail("пустой ETag PutObject — ошибка")
        } catch let e as S3Error {
            XCTAssertEqual(e.code, "MissingETag")
        }
    }

    func testTimeoutEscalatesPerOperationAndResetsOnSuccess() async throws {
        let client = makeClient()
        let opId = URLSessionS3Client.opId(key: "k", kind: "part", part: 1)
        XCTAssertEqual(client.resourceTimeout(for: opId), 600)
        XCTAssertEqual(URLSessionS3Client.requestTimeout, 60)

        StubURLProtocol.handler = { _ in StubURLProtocol.Stub(error: URLError(.timedOut)) }
        for expected in [1200.0, 2400.0] {
            do {
                _ = try await client.uploadPart(key: "k", uploadId: "u", partNumber: 1,
                                                body: Data("x".utf8),
                                                config: testConfig(), credentials: testCredentials())
                XCTFail("ожидался таймаут")
            } catch let e as S3Error {
                XCTAssertTrue(e.timedOut)
                XCTAssertTrue(e.isRetryable)
            }
            XCTAssertEqual(client.resourceTimeout(for: opId), expected,
                           "повторы одной части не должны идти с одинаковым таймаутом")
        }
        // Другая операция не затронута.
        XCTAssertEqual(client.resourceTimeout(for: URLSessionS3Client.opId(key: "k", kind: "part", part: 2)), 600)

        StubURLProtocol.handler = { _ in StubURLProtocol.Stub(status: 200, headers: ["ETag": "\"ok\""]) }
        _ = try await client.uploadPart(key: "k", uploadId: "u", partNumber: 1,
                                        body: Data("x".utf8),
                                        config: testConfig(), credentials: testCredentials())
        XCTAssertEqual(client.resourceTimeout(for: opId), 600, "после успеха эскалация сбрасывается")
    }
}
