import Foundation
import XCTest
@testable import MCPKit

/// Клиент API: endpoint.json и token на каждый вызов, проверки, заголовки, ошибки, транспорт.
final class APIClientTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = makeTempRoot()
        MCPStubProtocol.reset()
    }

    override func tearDown() {
        MCPStubProtocol.reset()
        try? FileManager.default.removeItem(at: root)
        root = nil
        super.tearDown()
    }

    private func expectNotRunning(_ block: () async throws -> Void) async {
        do {
            try await block()
            XCTFail("ожидалась ошибка «приложение не запущено»")
        } catch let e as APIError {
            XCTAssertEqual(e.message, launchMessage)
        } catch {
            XCTFail("неожиданная ошибка: \(error)")
        }
    }

    // MARK: - Проверки endpoint

    func testMissingEndpointFile() async {
        await expectNotRunning { _ = try await makeClient(root: root).getJSON(path: "/v1/status") }
    }

    func testDeadProcess() async {
        writeAPIFiles(root: root, pid: 999_999) // заведомо несуществующий pid
        XCTAssertFalse(APIClient.processAlive(999_999))
        XCTAssertTrue(APIClient.processAlive(getpid()))
        await expectNotRunning { _ = try await makeClient(root: root).getJSON(path: "/v1/status") }
    }

    func testBadPort() async {
        for port in [0, -1, 65536] {
            writeAPIFiles(root: root, port: port)
            await expectNotRunning { _ = try await makeClient(root: root).getJSON(path: "/v1/status") }
        }
    }

    func testMissingToken() async {
        writeAPIFiles(root: root)
        try! FileManager.default.removeItem(at: root.appendingPathComponent("api/token"))
        await expectNotRunning { _ = try await makeClient(root: root).getJSON(path: "/v1/status") }
    }

    func testCorruptEndpoint() async {
        let api = root.appendingPathComponent("api", isDirectory: true)
        try! FileManager.default.createDirectory(at: api, withIntermediateDirectories: true)
        try! Data("не json".utf8).write(to: api.appendingPathComponent("endpoint.json"))
        try! "token".write(to: api.appendingPathComponent("token"), atomically: true, encoding: .utf8)
        await expectNotRunning { _ = try await makeClient(root: root).getJSON(path: "/v1/status") }
    }

    // MARK: - Форма запроса

    func testRequestShape() async throws {
        writeAPIFiles(root: root)
        MCPStubProtocol.handler = { _ in .init(status: 200, chunks: [Data(#"{"ok":true}"#.utf8)]) }
        _ = try await makeClient(root: root).getJSON(path: "/v1/status")

        let requests = MCPStubProtocol.requests
        XCTAssertEqual(requests.count, 1)
        let req = requests[0]
        XCTAssertEqual(req.url?.scheme, "http")
        XCTAssertEqual(req.url?.host, "127.0.0.1")
        XCTAssertEqual(req.url?.port, 8799)
        XCTAssertEqual(req.url?.path, "/v1/status")
        XCTAssertEqual(req.httpMethod, "GET")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer \(testToken)")
        XCTAssertNil(req.value(forHTTPHeaderField: "Origin"))
    }

    func testTokenAndPortRereadEachCall() async throws {
        writeAPIFiles(root: root, port: 8799, token: "token-a")
        MCPStubProtocol.handler = { _ in .init(status: 200, chunks: [Data("{}".utf8)]) }
        let client = makeClient(root: root)
        _ = try await client.getJSON(path: "/v1/status")

        writeAPIFiles(root: root, port: 9001, token: "token-b")
        _ = try await client.getJSON(path: "/v1/status")

        let requests = MCPStubProtocol.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].url?.port, 8799)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer token-a")
        XCTAssertEqual(requests[1].url?.port, 9001)
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer token-b")
    }

    func testQueryEncoding() async throws {
        writeAPIFiles(root: root)
        MCPStubProtocol.handler = { _ in .init(status: 200, chunks: [Data("{}".utf8)]) }
        _ = try await makeClient(root: root).getJSON(path: "/v1/recordings",
                                                     query: [URLQueryItem(name: "query", value: "планёрка & ещё")])
        let url = MCPStubProtocol.requests[0].url!
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        XCTAssertEqual(comps?.queryItems?.first(where: { $0.name == "query" })?.value, "планёрка & ещё")
    }

    // MARK: - Ошибки транспорта и API

    func testConnectionRefused() async {
        writeAPIFiles(root: root)
        MCPStubProtocol.handler = { _ in .init(error: URLError(.cannotConnectToHost)) }
        await expectNotRunning { _ = try await makeClient(root: root).getJSON(path: "/v1/status") }
    }

    func testTimeout() async {
        writeAPIFiles(root: root)
        MCPStubProtocol.handler = { _ in .init(error: URLError(.timedOut)) }
        do {
            _ = try await makeClient(root: root).getJSON(path: "/v1/status")
            XCTFail("ожидался таймаут")
        } catch let e as APIError {
            XCTAssertTrue(e.message.contains("таймаут"))
        } catch {
            XCTFail("неожиданная ошибка: \(error)")
        }
    }

    func testHTTPErrorEnvelope() async {
        writeAPIFiles(root: root)
        MCPStubProtocol.handler = { _ in
            .init(status: 404, chunks: [Data(#"{"error":{"code":"not_found","message":"Запись не найдена"}}"#.utf8)])
        }
        do {
            _ = try await makeClient(root: root).getJSON(path: "/v1/recordings/\(testID)")
            XCTFail("ожидалась ошибка 404")
        } catch let e as APIError {
            XCTAssertEqual(e.message, "Запись не найдена")
            if case .http(let status, let code, _) = e {
                XCTAssertEqual(status, 404)
                XCTAssertEqual(code, "not_found")
            } else {
                XCTFail("ожидался APIError.http")
            }
        } catch {
            XCTFail("неожиданная ошибка: \(error)")
        }
    }

    func testTokenNeverInErrorMessages() async {
        writeAPIFiles(root: root)
        var messages: [String] = []
        MCPStubProtocol.handler = { _ in .init(error: URLError(.cannotConnectToHost)) }
        do { _ = try await makeClient(root: root).getJSON(path: "/v1/status") }
        catch let e as APIError { messages.append(e.message) } catch {}
        MCPStubProtocol.handler = { _ in .init(error: URLError(.timedOut)) }
        do { _ = try await makeClient(root: root).getJSON(path: "/v1/status") }
        catch let e as APIError { messages.append(e.message) } catch {}
        MCPStubProtocol.handler = { _ in .init(status: 500, chunks: [Data("{}".utf8)]) }
        do { _ = try await makeClient(root: root).getJSON(path: "/v1/status") }
        catch let e as APIError { messages.append(e.message) } catch {}
        XCTAssertFalse(messages.isEmpty)
        for message in messages {
            XCTAssertFalse(message.contains(testToken), "токен не должен попадать в тексты ошибок")
        }
    }

    // MARK: - Переадресации и конфигурация

    func testRedirectNotFollowed() async {
        writeAPIFiles(root: root)
        let evil = URL(string: "http://127.0.0.1:9/v1/evil")!
        MCPStubProtocol.handler = { _ in .init(redirect: evil) }
        do {
            _ = try await makeClient(root: root).getJSON(path: "/v1/status")
            XCTFail("редирект не должен считаться успехом")
        } catch let e as APIError {
            if case .http(let status, _, _) = e { XCTAssertEqual(status, 302) }
        } catch {
            XCTFail("неожиданная ошибка: \(error)")
        }
        let requests = MCPStubProtocol.requests
        XCTAssertEqual(requests.count, 1, "за редиректом не должны следовать")
        XCTAssertEqual(requests[0].url?.path, "/v1/status")
    }

    func testSessionConfig() {
        let client = makeClient(root: root)
        XCTAssertEqual(client.config.timeoutIntervalForRequest, 15)
        XCTAssertEqual(client.config.timeoutIntervalForResource, 15)
        XCTAssertEqual(client.config.connectionProxyDictionary?.count, 0)
        XCTAssertTrue(client.config.protocolClasses?.contains(where: { $0 == MCPStubProtocol.self }) == true)
    }

    // MARK: - Команды и текст

    func testPostCommand409WithOutcome() async throws {
        writeAPIFiles(root: root)
        MCPStubProtocol.handler = { _ in
            .init(status: 409, chunks: [Data(#"{"outcome":"busy","changed":false,"status":{"state":"saving"}}"#.utf8)])
        }
        let body = try await makeClient(root: root).postCommand(path: "/v1/recording/start")
        XCTAssertEqual(body["outcome"] as? String, "busy")
        XCTAssertEqual(MCPStubProtocol.requests[0].httpMethod, "POST")
    }

    func testPostCommand409ErrorEnvelope() async {
        writeAPIFiles(root: root)
        MCPStubProtocol.handler = { _ in
            .init(status: 409, chunks: [Data(#"{"error":{"code":"conflict","message":"Запись ещё идёт"}}"#.utf8)])
        }
        do {
            _ = try await makeClient(root: root).postCommand(path: "/v1/recording/start")
            XCTFail("ожидалась ошибка conflict")
        } catch let e as APIError {
            XCTAssertEqual(e.message, "Запись ещё идёт")
        } catch {
            XCTFail("неожиданная ошибка: \(error)")
        }
    }

    func testGetText() async throws {
        writeAPIFiles(root: root)
        let md = "# Расшифровка\n\n[00:00:01.250] **Я** (mic): Привет!\n"
        MCPStubProtocol.handler = { _ in .init(status: 200, chunks: [Data(md.utf8)]) }
        let text = try await makeClient(root: root).getText(path: "/v1/recordings/\(testID)/transcript",
                                                            query: [URLQueryItem(name: "format", value: "md")])
        XCTAssertEqual(text, md)
    }
}
