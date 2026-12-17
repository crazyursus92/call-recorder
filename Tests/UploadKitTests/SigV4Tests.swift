import XCTest
@testable import UploadKit

final class SigV4Tests: XCTestCase {
    /// Официальный вектор AWS: GET Object с Range, examplebucket, 20130524T000000Z.
    func testOfficialAWSVector() throws {
        let creds = S3Credentials(accessKeyId: "AKIAIOSFODNN7EXAMPLE",
                                  secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
        var comps = DateComponents()
        comps.year = 2013; comps.month = 5; comps.day = 24
        comps.hour = 0; comps.minute = 0; comps.second = 0
        comps.timeZone = TimeZone(identifier: "UTC")
        let date = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: comps))

        let signed = SigV4.signedHeaders(
            method: "GET",
            url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!,
            headers: ["Range": "bytes=0-9"],
            payloadHash: SigV4.emptyPayloadHash,
            credentials: creds,
            region: "us-east-1",
            date: date)

        XCTAssertEqual(signed["x-amz-date"], "20130524T000000Z")
        XCTAssertEqual(signed["x-amz-content-sha256"],
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let auth = try XCTUnwrap(signed["authorization"])
        XCTAssertTrue(auth.contains("SignedHeaders=host;range;x-amz-content-sha256;x-amz-date"))
        XCTAssertTrue(auth.contains("Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request"))
        let signature = try XCTUnwrap(auth.components(separatedBy: "Signature=").last)
        XCTAssertEqual(signature, "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
    }

    func testSha256KnownVector() {
        XCTAssertEqual(SigV4.sha256Hex(Data("abc".utf8)),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testCanonicalQuerySortedAndEncoded() {
        let url = URL(string: "https://b.s3.amazonaws.com/k?uploadId=abc&partNumber=2&a=x%20y")!
        XCTAssertEqual(SigV4.canonicalQuery(url), "a=x%20y&partNumber=2&uploadId=abc")
        XCTAssertEqual(SigV4.canonicalQuery(URL(string: "https://b.s3.amazonaws.com/k")!), "")
    }

    func testCanonicalURI() {
        XCTAssertEqual(SigV4.canonicalURI(URL(string: "https://h.com")!), "/")
        XCTAssertEqual(SigV4.canonicalURI(URL(string: "https://h.com/a%20b/c.m4a")!), "/a%20b/c.m4a")
    }

    func testHostHeader() {
        XCTAssertEqual(SigV4.hostHeader(URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!),
                       "examplebucket.s3.amazonaws.com")
        XCTAssertEqual(SigV4.hostHeader(URL(string: "http://127.0.0.1:9000/b/k")!), "127.0.0.1:9000")
        XCTAssertEqual(SigV4.hostHeader(URL(string: "https://h.com:443/k")!), "h.com")
    }

    func testObjectURLPathStyleAndVirtualHosted() throws {
        let client = URLSessionS3Client()
        let key = "calls/2026/12/04/20261204-143012-ab12/mic.m4a"
        let pathStyle = S3Config(endpoint: URL(string: "http://127.0.0.1:9000")!,
                                 region: "us-east-1", bucket: "bucket", pathStyle: true)
        XCTAssertEqual(try client.objectURL(key: key, config: pathStyle).absoluteString,
                       "http://127.0.0.1:9000/bucket/" + key)
        let vhost = S3Config(endpoint: URL(string: "https://s3.example.com")!,
                             region: "us-east-1", bucket: "bucket", pathStyle: false)
        XCTAssertEqual(try client.objectURL(key: key, config: vhost).absoluteString,
                       "https://bucket.s3.example.com/" + key)
    }

    func testUriEncodeUTF8BytesUppercase() {
        XCTAssertEqual(SigV4.uriEncode("звонки"), "%D0%B7%D0%B2%D0%BE%D0%BD%D0%BA%D0%B8")
        XCTAssertEqual(SigV4.uriEncode("a b"), "a%20b")
        XCTAssertEqual(SigV4.uriEncode("a+b"), "a%2Bb")
        XCTAssertEqual(SigV4.uriEncode("!"), "%21")
        XCTAssertEqual(SigV4.uriEncode("aZ0-._~"), "aZ0-._~")
    }

    /// Нелатинский префикс: URL собирается без падения, канонизация и подпись используют те же байты.
    func testNonAsciiPrefixURLAndSignature() throws {
        let client = URLSessionS3Client()
        let config = S3Config(endpoint: URL(string: "https://s3.example.com")!,
                              region: "us-east-1", bucket: "bucket", prefix: "звонки")
        let key = "звонки/2026/12/04/20261204-143012-ab12/mic.m4a"
        let url = try client.objectURL(key: key, config: config)
        let encodedKey = "%D0%B7%D0%B2%D0%BE%D0%BD%D0%BA%D0%B8/2026/12/04/20261204-143012-ab12/mic.m4a"
        XCTAssertEqual(url.absoluteString, "https://s3.example.com/bucket/" + encodedKey)
        XCTAssertEqual(SigV4.canonicalURI(url), "/bucket/" + encodedKey)
        let signed = SigV4.signedHeaders(method: "PUT", url: url, headers: [:],
                                         payloadHash: SigV4.emptyPayloadHash,
                                         credentials: S3Credentials(accessKeyId: "AKIAIOSFODNN7EXAMPLE",
                                                                    secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"),
                                         region: "us-east-1",
                                         date: Date(timeIntervalSince1970: 1_369_353_600))
        let auth = try XCTUnwrap(signed["authorization"])
        XCTAssertTrue(auth.contains("Signature="))
        XCTAssertEqual(auth.components(separatedBy: "Signature=").last?.count, 64)
        // Пробел и плюс в ключе тоже кодируются корректно.
        let url2 = try client.objectURL(key: "a b/c+d.m4a", config: config)
        XCTAssertTrue(url2.absoluteString.hasSuffix("/a%20b/c%2Bd.m4a"))
    }

    func testValidateConfig() {
        let ok = S3Config(endpoint: URL(string: "https://s3.example.com")!, region: "us-east-1", bucket: "bucket")
        XCTAssertNil(S3Config.validate(ok))
        // Нелатинский префикс, пробел и плюс допустимы — кодируются корректно.
        XCTAssertNil(S3Config.validate(S3Config(endpoint: ok.endpoint, region: "us-east-1", bucket: "bucket", prefix: "звонки")))
        XCTAssertNil(S3Config.validate(S3Config(endpoint: ok.endpoint, region: "us-east-1", bucket: "bucket", prefix: "a b")))
        XCTAssertNil(S3Config.validate(S3Config(endpoint: ok.endpoint, region: "us-east-1", bucket: "bucket", prefix: "a+b")))
        // Пустой бакет.
        XCTAssertNotNil(S3Config.validate(S3Config(endpoint: ok.endpoint, region: "us-east-1", bucket: "")))
        // Неверный эндпойнт.
        XCTAssertNotNil(S3Config.validate(S3Config(endpoint: URL(string: "ftp://s3.example.com")!, region: "us-east-1", bucket: "bucket")))
        XCTAssertNotNil(S3Config.validate(S3Config(endpoint: URL(string: "https://")!, region: "us-east-1", bucket: "bucket")))
        // Префикс с ведущим слешем и управляющими символами.
        XCTAssertNotNil(S3Config.validate(S3Config(endpoint: ok.endpoint, region: "us-east-1", bucket: "bucket", prefix: "/calls")))
        XCTAssertNotNil(S3Config.validate(S3Config(endpoint: ok.endpoint, region: "us-east-1", bucket: "bucket", prefix: "a\nb")))
    }
}
