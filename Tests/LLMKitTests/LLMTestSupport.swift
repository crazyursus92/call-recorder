import Foundation
@testable import LLMKit

/// Временный каталог теста.
func makeTempDir() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("llmkit-tests-" + UUID().uuidString)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Исполняемый shell-скрипт, имитирующий CLI.
func makeFakeScript(dir: URL, name: String, body: String) throws -> URL {
    let url = dir.appendingPathComponent(name)
    // -f: скрипт не читает ~/.zshenv машины (её PATH и вывод не попадают в тест).
    try ("#!/bin/zsh -f\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

func writeTranscript(dir: URL, text: String = "Валерий: привет. Мария: привет. Обсудили план.") throws -> URL {
    let url = dir.appendingPathComponent("transcript.md")
    try text.write(to: url, atomically: true, encoding: .utf8)
    return url
}

/// Заглушка URLSession для HTTP-провайдеров.
final class LLMStubProtocol: URLProtocol {
    struct Stub {
        var status: Int = 200
        var body: Data = Data()
        var error: Error?
    }

    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> Stub)?
    static var handler: ((URLRequest) -> Stub)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }

    static func makeSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [LLMStubProtocol.self]
        return URLSession(configuration: cfg)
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
                                   httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Тело запроса из заглушки (httpBody может быть пустым при стриминге — берём httpBodyStream).
func stubBody(_ request: URLRequest) -> Data {
    if let body = request.httpBody, !body.isEmpty { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    let size = 4096
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
    defer { buffer.deallocate() }
    while stream.hasBytesAvailable {
        let read = stream.read(buffer, maxLength: size)
        if read <= 0 { break }
        data.append(buffer, count: read)
    }
    return data
}

func waitUntilLLM(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return condition()
}
