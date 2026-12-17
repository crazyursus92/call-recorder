import Foundation
import XCTest
@testable import MCPKit

let testID = "20261217-120000-ab12"
let testToken = "test-secret-token-0123456789abcdef"
let launchMessage = "Запустите CallRecorder и включите API в настройках"

/// Заглушка URLSession: canned-ответы без сети, куски для потоковой загрузки, редиректы.
final class MCPStubProtocol: URLProtocol {
    struct Stub {
        var status: Int = 200
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        var error: Error?
        var redirect: URL?
    }

    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> Stub)?
    private static var _requests: [URLRequest] = []

    static var handler: ((URLRequest) -> Stub)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }
    static var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }; return _requests
    }
    static func reset() {
        lock.lock(); _handler = nil; _requests = []; lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._requests.append(request)
        let handler = Self._handler
        Self.lock.unlock()
        let stub = handler?(request) ?? Stub()

        if let target = stub.redirect {
            let resp = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1",
                                       headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: resp)
            return
        }
        if stub.chunks.isEmpty, let error = stub.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: stub.status,
                                   httpVersion: "HTTP/1.1", headerFields: stub.headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        for chunk in stub.chunks { client?.urlProtocol(self, didLoad: chunk) }
        if let error = stub.error {
            client?.urlProtocol(self, didFailWithError: error)
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

// MARK: - Помощники

func makeTempRoot() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("mcpkit-tests-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func writeAPIFiles(root: URL, port: Int = 8799, pid: Int32 = getpid(), token: String = testToken) {
    let api = root.appendingPathComponent("api", isDirectory: true)
    try! FileManager.default.createDirectory(at: api, withIntermediateDirectories: true)
    let endpoint: [String: Any] = ["schema": 1, "port": port, "pid": Int(pid)]
    let data = try! JSONSerialization.data(withJSONObject: endpoint)
    try! data.write(to: api.appendingPathComponent("endpoint.json"))
    try! (token + "\n").write(to: api.appendingPathComponent("token"), atomically: true, encoding: .utf8)
}

func makeClient(root: URL) -> APIClient {
    APIClient(root: root, protocolClasses: [MCPStubProtocol.self])
}

func makeServer(root: URL) -> MCPServer {
    MCPServer(root: root, client: makeClient(root: root))
}

/// Строка запроса JSON-RPC. id = nil — уведомление (без id).
func rpcLine(_ method: String, params: [String: Any]? = nil, id: Any? = 1) -> String {
    var obj: [String: Any] = ["jsonrpc": "2.0", "method": method]
    if let id { obj["id"] = id }
    if let params { obj["params"] = params }
    return String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!
}

func toolCallLine(_ name: String, arguments: [String: Any]? = nil, id: Any? = 1) -> String {
    var params: [String: Any] = ["name": name]
    if let arguments { params["arguments"] = arguments }
    return rpcLine("tools/call", params: params, id: id)
}

func parseJSON(_ text: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
}

func jsonText(_ object: [String: Any]) -> String {
    String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
}

extension XCTestCase {
    /// Ответ сервера разобран; заодно проверяет, что ответ — одна строка.
    func sendLine(_ server: MCPServer, _ text: String,
                  file: StaticString = #filePath, line: UInt = #line) async -> [String: Any] {
        guard let reply = await server.handle(line: text) else {
            XCTFail("ожидался ответ, получен nil", file: file, line: line)
            return [:]
        }
        XCTAssertFalse(reply.contains("\n"), "ответ должен быть одной строкой", file: file, line: line)
        guard let obj = parseJSON(reply) else {
            XCTFail("ответ не JSON: \(reply)", file: file, line: line)
            return [:]
        }
        XCTAssertEqual(obj["jsonrpc"] as? String, "2.0", file: file, line: line)
        return obj
    }
}
