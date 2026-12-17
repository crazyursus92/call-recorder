import Foundation
@testable import UpdateKit
import XCTest

final class UpdateTransferTests: XCTestCase {
    func testStopsHTTPSResponseAtDeclaredSizeWithoutContentLength() async throws {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [Stub.self]
        let url = try XCTUnwrap(URL(string: "https://updates.example.test/archive"))
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(FileManager.default.createFile(atPath: path.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: path) }
        let output = try FileHandle(forWritingTo: path)
        defer { try? output.close() }

        do {
            _ = try await UpdateTransfer.fetch(url, using: session, limit: 3, file: output)
            XCTFail("Ожидался отказ при превышении размера")
        } catch {
            XCTAssertEqual((error as? UpdateError)?.code, "size")
            XCTAssertLessThanOrEqual(try Data(contentsOf: path).count, 3)
        }
    }

    func testCancelsHTTPSImmediately() async throws {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [Stub.self]
        let url = try XCTUnwrap(URL(string: "https://updates.example.test/wait"))
        let task = Task { try await UpdateTransfer.fetch(url, using: session, limit: 32) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Ожидалась отмена загрузки")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    private final class Stub: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, url.path != "/wait",
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data([1, 2]))
            client?.urlProtocol(self, didLoad: Data([3, 4]))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
}
