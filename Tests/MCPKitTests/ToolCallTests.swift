import Foundation
import XCTest
@testable import MCPKit

/// tools/call: все инструменты, ошибки API, расшифровка по знакам, сохранение файла.
final class ToolCallTests: XCTestCase {
    private var root: URL!
    private var server: MCPServer!

    override func setUp() {
        super.setUp()
        root = makeTempRoot()
        writeAPIFiles(root: root)
        server = makeServer(root: root)
        MCPStubProtocol.reset()
    }

    override func tearDown() {
        MCPStubProtocol.reset()
        try? FileManager.default.removeItem(at: root)
        server = nil
        root = nil
        super.tearDown()
    }

    private func stubJSON(_ object: [String: Any], status: Int = 200) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        MCPStubProtocol.handler = { _ in .init(status: status, chunks: [data]) }
    }

    /// tools/call с проверкой результата верхнего уровня.
    private func call(_ name: String, _ args: [String: Any]? = nil) async -> [String: Any] {
        let reply = await sendLine(server, toolCallLine(name, arguments: args))
        guard let result = reply["result"] as? [String: Any] else {
            XCTFail("ожидался result, получен ответ: \(reply)")
            return [:]
        }
        return result
    }

    private func expectInvalidParams(_ name: String, _ args: [String: Any]?) async {
        let reply = await sendLine(server, toolCallLine(name, arguments: args))
        let error = reply["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? Int, -32602, "инструмент \(name), аргументы \(String(describing: args))")
    }

    private func contentText(_ result: [String: Any]) -> String? {
        let content = result["content"] as? [[String: Any]]
        XCTAssertEqual(content?.count, 1)
        XCTAssertEqual(content?.first?["type"] as? String, "text")
        return content?.first?["text"] as? String
    }

    private func assertSuccess(_ result: [String: Any], matches object: [String: Any],
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result["isError"] as? Bool, false, file: file, line: line)
        let structured = result["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured as NSDictionary?, object as NSDictionary, file: file, line: line)
        if let text = contentText(result), let parsed = parseJSON(text) {
            XCTAssertEqual(parsed as NSDictionary, object as NSDictionary, "content должен содержать тот же JSON",
                           file: file, line: line)
        } else {
            XCTFail("content.text должен быть JSON", file: file, line: line)
        }
    }

    // MARK: - Статус и команды

    func testRecordingStatus() async {
        let status: [String: Any] = ["state": "idle", "auto_record": false, "recording": NSNull(),
                                     "last_recording_id": NSNull(), "error": NSNull(), "app_version": "0.1.0"]
        stubJSON(status)
        let result = await call("recording_status")
        assertSuccess(result, matches: status)
        XCTAssertEqual(MCPStubProtocol.requests[0].url?.path, "/v1/status")
    }

    func testStartRecording() async {
        let body: [String: Any] = ["outcome": "started", "changed": true,
                                   "status": ["state": "recording", "app_version": "0.1.0"]]
        stubJSON(body)
        let result = await call("start_recording")
        assertSuccess(result, matches: body)
        let req = MCPStubProtocol.requests[0]
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.path, "/v1/recording/start")
    }

    func testStopNotRecordingIsSuccess() async {
        let body: [String: Any] = ["outcome": "not_recording", "changed": false, "status": ["state": "idle"]]
        stubJSON(body)
        let result = await call("stop_recording")
        assertSuccess(result, matches: body)
        XCTAssertEqual(MCPStubProtocol.requests[0].url?.path, "/v1/recording/stop")
    }

    func testSplitBusyIsToolError() async {
        stubJSON(["outcome": "busy", "changed": false, "status": ["state": "saving"]], status: 409)
        let result = await call("split_recording")
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertNil(result["structuredContent"])
        let text = contentText(result) ?? ""
        XCTAssertTrue(text.contains("занят"), "текст: \(text)")
        XCTAssertEqual(MCPStubProtocol.requests[0].url?.path, "/v1/recording/split")
    }

    func testStartFailedShowsReason() async {
        stubJSON(["outcome": "failed", "changed": false,
                  "status": ["state": "idle", "error": "Нет права на запись системного звука"]], status: 409)
        let result = await call("start_recording")
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual(contentText(result), "Нет права на запись системного звука")
    }

    func testAppNotRunningIsToolError() async {
        try! FileManager.default.removeItem(at: root.appendingPathComponent("api"))
        let result = await call("recording_status")
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual(contentText(result), launchMessage)
    }

    // MARK: - Список и карточка

    func testListRecordingsForwardsParams() async {
        stubJSON(["recordings": [], "next_before": NSNull()])
        let result = await call("list_recordings", ["limit": 5, "before": testID, "query": "планёрка"])
        XCTAssertEqual(result["isError"] as? Bool, false)
        let url = MCPStubProtocol.requests[0].url!
        XCTAssertEqual(url.path, "/v1/recordings")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first(where: { $0.name == "limit" })?.value, "5")
        XCTAssertEqual(items.first(where: { $0.name == "before" })?.value, testID)
        XCTAssertEqual(items.first(where: { $0.name == "query" })?.value, "планёрка")
    }

    func testListRecordingsDefaults() async {
        stubJSON(["recordings": [], "next_before": NSNull()])
        _ = await call("list_recordings")
        let url = MCPStubProtocol.requests[0].url!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first(where: { $0.name == "limit" })?.value, "20")
        XCTAssertNil(items.first(where: { $0.name == "before" }))
        XCTAssertNil(items.first(where: { $0.name == "query" }))
    }

    func testListInvalidParams() async {
        let cases: [[String: Any]] = [["limit": 0], ["limit": 101], ["limit": "20"], ["limit": true],
                                      ["limit": 2.5], ["before": "не-id"], ["query": 5]]
        for args in cases {
            await expectInvalidParams("list_recordings", args)
        }
        XCTAssertTrue(MCPStubProtocol.requests.isEmpty, "до сети дело не доходит")
    }

    func testSearchMeetingsForwardsParams() async {
        let body: [String: Any] = ["results": [], "truncated": false]
        stubJSON(body)
        let result = await call("search_meetings", ["query": "Ozon поставка", "since": "2026-11-18", "until": "2026-12-18", "limit": 5])
        assertSuccess(result, matches: body)
        let url = MCPStubProtocol.requests[0].url!
        XCTAssertEqual(url.path, "/v1/search")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first(where: { $0.name == "query" })?.value, "Ozon поставка")
        XCTAssertEqual(items.first(where: { $0.name == "since" })?.value, "2026-11-18")
        XCTAssertEqual(items.first(where: { $0.name == "until" })?.value, "2026-12-18")
        XCTAssertEqual(items.first(where: { $0.name == "limit" })?.value, "5")
    }

    func testSearchMeetingsInvalidParams() async {
        let cases: [[String: Any]] = [[:], ["query": ""], ["query": "  "], ["query": 5], ["query": "x", "limit": 51],
                                      ["query": "x", "since": "18.12.2026"], ["query": "x", "until": 20261218],
                                      ["query": String(repeating: "я", count: 201)]]
        for args in cases { await expectInvalidParams("search_meetings", args) }
        XCTAssertTrue(MCPStubProtocol.requests.isEmpty, "до сети дело не доходит")
    }

    func testGetAnalysis() async {
        stubJSON(["results": [["template": "summary", "text": "Итог", "created_at": "2026-12-18T10:00:00Z"]]])
        let result = await call("get_analysis", ["id": testID])
        assertSuccess(result, matches: ["id": testID,
                                        "results": [["template": "summary", "text": "Итог", "created_at": "2026-12-18T10:00:00Z"]]])
        XCTAssertEqual(MCPStubProtocol.requests[0].url?.path, "/v1/recordings/\(testID)/analysis")
        await expectInvalidParams("get_analysis", ["id": "../etc"])
    }

    func testGetRecording() async {
        let recording: [String: Any] = ["id": testID, "title": "Созвон", "app_name": "Zoom",
                                        "duration_sec": 60, "files": [], "has_transcript": false, "uploaded": false]
        stubJSON(recording)
        let result = await call("get_recording", ["id": testID])
        assertSuccess(result, matches: recording)
        XCTAssertEqual(MCPStubProtocol.requests[0].url?.path, "/v1/recordings/\(testID)")
    }

    func testGetRecordingInvalidID() async {
        for id in ["../etc", "20261217-120000-AB12", "20261217-120000-ab1", "x", "20261217-120000-ab12extra"] {
            await expectInvalidParams("get_recording", ["id": id])
        }
        await expectInvalidParams("get_recording", [:])
        XCTAssertTrue(MCPStubProtocol.requests.isEmpty)
    }

    func testUnknownToolAndBadArguments() async {
        await expectInvalidParams("no_such_tool", [:])
        let reply = await sendLine(server, #"{"jsonrpc":"2.0","method":"tools/call","params":{},"id":1}"#)
        XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? Int, -32602)
        let reply2 = await sendLine(server, #"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"ping","arguments":5},"id":1}"#)
        XCTAssertEqual((reply2["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    // MARK: - Расшифровка

    func testGetTranscriptSlicing() async {
        let md = "# Расшифровка\n\n[00:00:01.250] **Я** (mic): Привет! 🙂\n"
        stubJSONText(md)
        let result = await call("get_transcript", ["id": testID, "offset": 2, "limit": 3])
        let chars = Array(md)
        let structured = result["structuredContent"] as? [String: Any]
        XCTAssertEqual(result["isError"] as? Bool, false)
        XCTAssertEqual(structured?["text"] as? String, String(chars[2..<5]))
        XCTAssertEqual(structured?["total"] as? Int, chars.count)
        XCTAssertEqual(structured?["offset"] as? Int, 2)
        XCTAssertEqual(structured?["next_offset"] as? Int, 5)
        XCTAssertEqual(structured?["id"] as? String, testID)

        let url = MCPStubProtocol.requests[0].url!
        XCTAssertEqual(url.path, "/v1/recordings/\(testID)/transcript")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first(where: { $0.name == "format" })?.value, "md")
    }

    func testGetTranscriptGraphemeClusters() async {
        let md = "аб👨‍👩‍👧гд" // семья — один знак
        stubJSONText(md)
        let result = await call("get_transcript", ["id": testID, "offset": 1, "limit": 2])
        let structured = result["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured?["text"] as? String, "б👨‍👩‍👧")
        XCTAssertEqual(structured?["total"] as? Int, 5)
        XCTAssertEqual(structured?["next_offset"] as? Int, 3)
    }

    func testGetTranscriptEndAndBeyond() async {
        let md = "абв"
        stubJSONText(md)
        let last = await call("get_transcript", ["id": testID, "offset": 2, "limit": 10])
        let structured = last["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured?["text"] as? String, "в")
        XCTAssertTrue(structured?["next_offset"] is NSNull)

        MCPStubProtocol.reset()
        stubJSONText(md)
        let beyond = await call("get_transcript", ["id": testID, "offset": 100])
        let structured2 = beyond["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured2?["text"] as? String, "")
        XCTAssertTrue(structured2?["next_offset"] is NSNull)
        XCTAssertEqual(structured2?["total"] as? Int, 3)
    }

    func testGetTranscriptDefaultLimit() async {
        let md = String(repeating: "а", count: 40_001)
        stubJSONText(md)
        let result = await call("get_transcript", ["id": testID])
        let structured = result["structuredContent"] as? [String: Any]
        XCTAssertEqual((structured?["text"] as? String)?.count, 40_000)
        XCTAssertEqual(structured?["total"] as? Int, 40_001)
        XCTAssertEqual(structured?["next_offset"] as? Int, 40_000)
    }

    func testGetTranscriptInvalidParams() async {
        await expectInvalidParams("get_transcript", ["id": testID, "offset": -1])
        await expectInvalidParams("get_transcript", ["id": testID, "limit": 0])
        await expectInvalidParams("get_transcript", ["id": testID, "limit": "много"])
        await expectInvalidParams("get_transcript", [:])
    }

    private func stubJSONText(_ text: String) {
        MCPStubProtocol.handler = { _ in .init(status: 200, chunks: [Data(text.utf8)]) }
    }

    // MARK: - Сохранение файла

    private func makeOutDir() -> URL {
        let dir = root.appendingPathComponent("out", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func saveArgs(_ dir: URL, name: String = "mic.m4a") -> [String: Any] {
        ["id": testID, "name": name, "directory": dir.path]
    }

    func testSaveRecordingFile() async throws {
        let dir = makeOutDir()
        let chunks = [Data(repeating: 0x01, count: 100_000),
                      Data(repeating: 0x02, count: 100_000),
                      Data(repeating: 0x03, count: 100_000)]
        MCPStubProtocol.handler = { _ in .init(status: 200, chunks: chunks) }
        let result = await call("save_recording_file", saveArgs(dir))
        XCTAssertEqual(result["isError"] as? Bool, false)

        let final = dir.appendingPathComponent("\(testID)-mic.m4a")
        let structured = result["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured?["path"] as? String, final.path)
        XCTAssertEqual(structured?["size"] as? Int, 300_000)
        XCTAssertEqual(structured?["existed"] as? Bool, false)

        let written = try Data(contentsOf: final)
        XCTAssertEqual(written, chunks.reduce(Data(), +))
        XCTAssertEqual(MCPStubProtocol.requests[0].url?.path, "/v1/recordings/\(testID)/files/mic.m4a")
        // временных файлов не осталось
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(left, ["\(testID)-mic.m4a"])
    }

    func testSaveInvalidName() async {
        let dir = makeOutDir()
        for name in ["evil.sh", "mic.aac", "../mic.m4a", ""] {
            await expectInvalidParams("save_recording_file", saveArgs(dir, name: name))
        }
        XCTAssertTrue(MCPStubProtocol.requests.isEmpty)
    }

    func testSaveInvalidDirectory() async throws {
        let file = root.appendingPathComponent("обычный-файл")
        try Data("x".utf8).write(to: file)
        let cases = ["relative/path", root.appendingPathComponent("нет-такой").path, file.path]
        for dir in cases {
            await expectInvalidParams("save_recording_file", ["id": testID, "name": "mic.m4a", "directory": dir])
        }
        await expectInvalidParams("save_recording_file", ["id": testID, "name": "mic.m4a"])
        XCTAssertTrue(MCPStubProtocol.requests.isEmpty)
    }

    func testSaveExistingFileNotOverwritten() async throws {
        let dir = makeOutDir()
        let final = dir.appendingPathComponent("\(testID)-mic.m4a")
        let sentinel = Data("старое содержимое".utf8)
        try sentinel.write(to: final)
        MCPStubProtocol.handler = { _ in
            XCTFail("при существующем файле не должно быть запроса к API")
            return .init()
        }
        let result = await call("save_recording_file", saveArgs(dir))
        XCTAssertEqual(result["isError"] as? Bool, false)
        let structured = result["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured?["existed"] as? Bool, true)
        XCTAssertEqual(structured?["path"] as? String, final.path)
        XCTAssertEqual(structured?["size"] as? Int, sentinel.count)
        XCTAssertEqual(try Data(contentsOf: final), sentinel)
        XCTAssertTrue(MCPStubProtocol.requests.isEmpty)
    }

    func testSaveRaceDoesNotOverwrite() async throws {
        let dir = makeOutDir()
        let final = dir.appendingPathComponent("\(testID)-mic.m4a")
        let sentinel = Data("появился во время загрузки".utf8)
        // Гонка: другой процесс создаёт целевой файл, пока идёт загрузка.
        MCPStubProtocol.handler = { _ in
            try! sentinel.write(to: final)
            return .init(status: 200, chunks: [Data(repeating: 0xFF, count: 1024)])
        }
        let result = await call("save_recording_file", saveArgs(dir))
        XCTAssertEqual(result["isError"] as? Bool, false)
        let structured = result["structuredContent"] as? [String: Any]
        XCTAssertEqual(structured?["existed"] as? Bool, true)
        XCTAssertEqual(try Data(contentsOf: final), sentinel, "существующий файл не перезаписывается даже при гонке")
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(left, ["\(testID)-mic.m4a"], "временный файл удалён")
    }

    func testSaveMidStreamFailureCleansTemp() async throws {
        let dir = makeOutDir()
        MCPStubProtocol.handler = { _ in
            .init(status: 200, chunks: [Data(repeating: 0x01, count: 1024)], error: URLError(.networkConnectionLost))
        }
        let result = await call("save_recording_file", saveArgs(dir))
        XCTAssertEqual(result["isError"] as? Bool, true)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(left.isEmpty, "ни целевого, ни временного файла: \(left)")
    }

    func testSaveHTTPErrorCleansTemp() async throws {
        let dir = makeOutDir()
        MCPStubProtocol.handler = { _ in
            .init(status: 404, chunks: [Data(#"{"error":{"code":"not_found","message":"Запись не найдена"}}"#.utf8)])
        }
        let result = await call("save_recording_file", saveArgs(dir))
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual(contentText(result), "Запись не найдена")
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(left.isEmpty)
    }

    func testSaveRecordingInProgress() async throws {
        let dir = makeOutDir()
        MCPStubProtocol.handler = { _ in
            .init(status: 409, chunks: [Data(#"{"error":{"code":"conflict","message":"Запись ещё идёт"}}"#.utf8)])
        }
        let result = await call("save_recording_file", saveArgs(dir))
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual(contentText(result), "Запись ещё идёт")
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(left.isEmpty)
    }
}
