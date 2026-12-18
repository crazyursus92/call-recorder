import XCTest
@testable import MCPKit

/// JSON-RPC 2.0: разбор, ошибки, идентификаторы, уведомления, initialize, ping, tools/list.
final class MCPKitTests: XCTestCase {
    private var root: URL!
    private var server: MCPServer!

    override func setUp() {
        super.setUp()
        root = makeTempRoot()
        server = makeServer(root: root)
    }

    override func tearDown() {
        MCPStubProtocol.reset()
        try? FileManager.default.removeItem(at: root)
        server = nil
        root = nil
        super.tearDown()
    }

    // MARK: - Ошибки протокола

    func testParseError() async {
        for bad in ["{не json", #"{"a":"#, "просто текст"] {
            let reply = await sendLine(server, bad)
            let error = reply["error"] as? [String: Any]
            XCTAssertEqual(error?["code"] as? Int, -32700)
            XCTAssertTrue(reply["id"] is NSNull)
        }
    }

    func testBlankLineIgnored() async {
        for blank in ["", "   ", "\t"] {
            let reply = await server.handle(line: blank)
            XCTAssertNil(reply)
        }
    }

    func testInvalidRequest() async {
        let cases: [String] = [
            #"{"method":"ping","id":1}"#,                       // нет jsonrpc
            #"{"jsonrpc":"1.0","method":"ping","id":1}"#,       // не та версия
            #"{"jsonrpc":"2.0","id":1}"#,                       // нет method
            #"{"jsonrpc":"2.0","method":42,"id":1}"#,           // method не строка
            #"{"jsonrpc":"2.0","method":"","id":1}"#,           // пустой method
            "[1,2,3]",                                          // массив (батчи не поддерживаются)
        ]
        for text in cases {
            let reply = await sendLine(server, text)
            let error = reply["error"] as? [String: Any]
            XCTAssertEqual(error?["code"] as? Int, -32600, "запрос: \(text)")
        }
        // Скаляр вне объекта: Foundation может отдать ошибку разбора или не-объект — оба ответа допустимы.
        let scalar = await sendLine(server, #""строка""#)
        let code = (scalar["error"] as? [String: Any])?["code"] as? Int
        XCTAssertTrue(code == -32600 || code == -32700)
    }

    func testInvalidIDType() async {
        for id in [true, [1], ["x": 1]] as [Any] {
            let text = rpcLine("ping", id: id)
            let reply = await sendLine(server, text)
            let error = reply["error"] as? [String: Any]
            XCTAssertEqual(error?["code"] as? Int, -32600)
            XCTAssertTrue(reply["id"] is NSNull, "нечитаемый id заменяется на null")
        }
    }

    func testUnknownMethod() async {
        let reply = await sendLine(server, rpcLine("no/such", id: 7))
        let error = reply["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? Int, -32601)
        XCTAssertEqual(reply["id"] as? Int, 7)
    }

    func testParamsMustBeObject() async {
        let reply = await sendLine(server, #"{"jsonrpc":"2.0","method":"ping","params":[1],"id":1}"#)
        let error = reply["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? Int, -32602)
    }

    // MARK: - Идентификаторы и уведомления

    func testIDPreserved() async {
        let stringID = await sendLine(server, rpcLine("ping", id: "abc-123"))
        XCTAssertEqual(stringID["id"] as? String, "abc-123")

        let numberID = await sendLine(server, rpcLine("ping", id: 42))
        XCTAssertEqual(numberID["id"] as? Int, 42)

        let nullID = await sendLine(server, rpcLine("ping", id: NSNull()))
        XCTAssertTrue(nullID["id"] is NSNull)

        let errorID = await sendLine(server, rpcLine("no/such", id: "s-1"))
        XCTAssertEqual(errorID["id"] as? String, "s-1")
        let errorNull = await sendLine(server, rpcLine("no/such", id: NSNull()))
        XCTAssertTrue(errorNull["id"] is NSNull)
    }

    func testNotificationsGetNoReply() async {
        for method in ["notifications/initialized", "ping", "tools/list", "no/such"] {
            let reply = await server.handle(line: rpcLine(method, id: nil))
            XCTAssertNil(reply, "уведомление \(method) не должно получать ответ")
        }
        let call = await server.handle(line: toolCallLine("recording_status", id: nil))
        XCTAssertNil(call)
    }

    // MARK: - initialize, ping

    func testInitializeEchoesSupportedVersion() async {
        for version in ["2025-11-25", "2025-06-18", "2025-03-26"] {
            let reply = await sendLine(server, rpcLine("initialize", params: ["protocolVersion": version]))
            let result = reply["result"] as? [String: Any]
            XCTAssertEqual(result?["protocolVersion"] as? String, version)
        }
    }

    func testInitializeFallsBackToNewest() async {
        for params in [["protocolVersion": "1999-01-01"], [:]] as [[String: Any]] {
            let reply = await sendLine(server, rpcLine("initialize", params: params))
            let result = reply["result"] as? [String: Any]
            XCTAssertEqual(result?["protocolVersion"] as? String, "2025-11-25")
            let serverInfo = result?["serverInfo"] as? [String: Any]
            XCTAssertEqual(serverInfo?["name"] as? String, "callrec-mcp")
            let capabilities = result?["capabilities"] as? [String: Any]
            XCTAssertNotNil(capabilities?["tools"])
        }
    }

    func testPing() async {
        let reply = await sendLine(server, rpcLine("ping"))
        let result = reply["result"] as? [String: Any]
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.count, 0)
    }

    // MARK: - tools/list

    func testToolsList() async {
        let reply = await sendLine(server, rpcLine("tools/list"))
        let result = reply["result"] as? [String: Any]
        let tools = result?["tools"] as? [[String: Any]]
        XCTAssertEqual(tools?.count, 10)
        let names = Set(tools?.compactMap { $0["name"] as? String } ?? [])
        XCTAssertEqual(names, ["recording_status", "start_recording", "stop_recording", "split_recording",
                               "list_recordings", "get_recording", "get_transcript", "save_recording_file",
                               "search_meetings", "get_analysis"])
        for tool in tools ?? [] {
            let schema = tool["inputSchema"] as? [String: Any]
            XCTAssertEqual(schema?["type"] as? String, "object")
            XCTAssertNotNil(schema?["properties"])
            XCTAssertNotNil(tool["description"] as? String)
            XCTAssertNotNil(tool["annotations"] as? [String: Any])
        }
    }

    func testToolHints() async {
        let reply = await sendLine(server, rpcLine("tools/list"))
        let tools = (reply["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        let byName = Dictionary(uniqueKeysWithValues: tools.map { ($0["name"] as! String, $0) })

        func hint(_ name: String, _ key: String) -> Bool? {
            (byName[name]?["annotations"] as? [String: Any])?[key] as? Bool
        }
        XCTAssertEqual(hint("recording_status", "readOnlyHint"), true)
        XCTAssertEqual(hint("start_recording", "readOnlyHint"), false)
        XCTAssertEqual(hint("start_recording", "destructiveHint"), false)
        XCTAssertEqual(hint("start_recording", "idempotentHint"), true)
        XCTAssertEqual(hint("stop_recording", "readOnlyHint"), false)
        XCTAssertEqual(hint("stop_recording", "destructiveHint"), false)
        XCTAssertEqual(hint("stop_recording", "idempotentHint"), true)
        XCTAssertEqual(hint("split_recording", "readOnlyHint"), false)
        XCTAssertEqual(hint("split_recording", "idempotentHint"), false)
        XCTAssertEqual(hint("list_recordings", "readOnlyHint"), true)
        XCTAssertEqual(hint("get_recording", "readOnlyHint"), true)
        XCTAssertEqual(hint("get_transcript", "readOnlyHint"), true)
        XCTAssertEqual(hint("save_recording_file", "readOnlyHint"), false)
        XCTAssertEqual(hint("save_recording_file", "destructiveHint"), false)

        let startDescription = byName["start_recording"]?["description"] as? String ?? ""
        XCTAssertTrue(startDescription.contains("явной просьбе"), "описание start_recording должно требовать явной просьбы")
    }

    func testToolSchemas() async {
        let reply = await sendLine(server, rpcLine("tools/list"))
        let tools = (reply["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        let byName = Dictionary(uniqueKeysWithValues: tools.map { ($0["name"] as! String, $0) })

        let transcript = byName["get_transcript"]?["inputSchema"] as? [String: Any]
        XCTAssertEqual(transcript?["required"] as? [String], ["id"])
        let props = transcript?["properties"] as? [String: Any]
        let limit = props?["limit"] as? [String: Any]
        XCTAssertEqual(limit?["default"] as? Int, 40000)
        let id = props?["id"] as? [String: Any]
        XCTAssertEqual(id?["pattern"] as? String, "^[0-9]{8}-[0-9]{6}-[a-z0-9]{4}$")

        let save = byName["save_recording_file"]?["inputSchema"] as? [String: Any]
        XCTAssertEqual(save?["required"] as? [String], ["id", "name", "directory"])
        let name = (save?["properties"] as? [String: Any])?["name"] as? [String: Any]
        XCTAssertEqual(name?["enum"] as? [String], ["mic.m4a", "system.m4a", "meta.json", "transcript.json", "transcript.md"])

        let list = byName["list_recordings"]?["inputSchema"] as? [String: Any]
        let limitSchema = (list?["properties"] as? [String: Any])?["limit"] as? [String: Any]
        XCTAssertEqual(limitSchema?["minimum"] as? Int, 1)
        XCTAssertEqual(limitSchema?["maximum"] as? Int, 100)
    }
}
