import Foundation
import XCTest
@testable import APIKit

let testToken = String(repeating: "ab", count: 32)
let testID = "20261217-120000-ab12"

final class APIKitTests: XCTestCase {
    func testIncrementalParserAndLimits() throws {
        var parser = HTTPParser()
        XCTAssertNil(try parser.receive(Data("POST /v1/recording/start HTTP/1.1\r\nContent-Length: 3\r\n\r".utf8)))
        XCTAssertNil(try parser.receive(Data("\nx".utf8)))
        let request = try XCTUnwrap(parser.receive(Data("yz".utf8)))
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, ["v1", "recording", "start"])
        XCTAssertNil(try parser.receive(Data("GET /v1/health HTTP/1.1\r\n\r\n".utf8)))

        let prefix = "GET /v1/health HTTP/1.1\r\nX-Fill: "
        let maximum = HTTPParser.headerLimit - prefix.utf8.count - 4
        XCTAssertNoThrow(try parse(prefix + String(repeating: "a", count: maximum) + "\r\n\r\n"))
        assertInvalid(prefix + String(repeating: "a", count: maximum + 1) + "\r\n\r\n", .tooLarge)
        assertInvalid(String(repeating: "x", count: HTTPParser.headerLimit), .tooLarge)
        var large = HTTPParser()
        XCTAssertNil(try large.receive(Data("POST /v1/recording/stop HTTP/1.1\r\nContent-Length: 65536\r\n\r\n".utf8)))
        XCTAssertNotNil(try large.receive(Data(repeating: 0, count: HTTPParser.bodyLimit)))
        assertInvalid("GET / HTTP/1.1\r\nContent-Length: 65537\r\n\r\n", .tooLarge)
    }

    func testInvalidFramingAndPaths() {
        for header in ["Content-Length: 0\r\ncontent-LENGTH: 0", "Content-Length : 0",
                       "Content-Length: 0, 0", "Content-Length: +0", "Content-Length: ",
                       "Content-Length: 0 0", "Content-Length: -1", "Transfer-Encoding: chunked",
                       "Transfer-Encoding: identity\r\nContent-Length: 0",
                       "X-Fill: x\r\n Content-Length: 0", "Host: a\r\nhost: b"] {
            assertInvalid("GET /v1/health HTTP/1.1\r\n" + header + "\r\n\r\n")
        }
        for path in ["/v1/recordings/../files/mic.m4a", "/v1/recordings/%2e%2E/files/mic.m4a",
                     "/v1/recordings/ab%2fcd", "/v1/recordings/ab%5ccd", "/v1/recordings/%00",
                     "/v1/recordings/%GG", "http://localhost:8799/v1/health", "//../v1/health"] {
            assertInvalid("GET \(path) HTTP/1.1\r\n\r\n")
        }
        assertInvalid("GET /v1/health HTTP/1.0\r\n\r\n")
        assertInvalid("GET /v1/recordings?limit=1&limit=2 HTTP/1.1\r\n\r\n")
    }

    func testAuthorizationHostAndOrigin() async throws {
        let router = APIRouter(port: 8799, token: testToken, control: FakeRecorder())
        let cases: [(String, String, String, Int)] = [
            ("GET /v1/health", "localhost:8799", "", 200),
            ("GET /v1/health", "LOCALHOST:8799", "", 200),
            ("GET /v1/health", "localhost", "", 403),
            ("GET /v1/health", "localhost:8800", "", 403),
            ("GET /v1/health", "localhost.evil:8799", "", 403),
            ("GET /v1/health", "", "", 403),
            ("GET /v1/health", "127.0.0.1:8799", "Origin:\r\n", 403),
            ("GET /v1/status", "127.0.0.1:8799", "Origin: null\r\n", 403),
            ("GET /v1/status", "127.0.0.1:8799", "", 401),
            ("GET /v1/status", "127.0.0.1:8799", "Authorization: Basic \(testToken)\r\n", 401),
            ("GET /v1/status", "127.0.0.1:8799", "Authorization: Bearer \(testToken)x\r\n", 401),
            ("GET /v1/status", "127.0.0.1:8799", "Authorization: bearer \(testToken)\r\n", 200),
            ("HEAD /v1/health", "127.0.0.1:8799", "", 401),
            ("HEAD /v1/health", "127.0.0.1:8799", "Authorization: Bearer \(testToken)\r\n", 405)
        ]
        for (request, host, headers, expected) in cases {
            let hostHeader = host.isEmpty ? "" : "Host: \(host)\r\n"
            let message = try parse("\(request) HTTP/1.1\r\n" + hostHeader + headers + "\r\n")
            let response = await router.response(to: message)
            XCTAssertEqual(response.status, expected, "\(request), \(host)")
            XCTAssertFalse(response.headers.keys.contains { $0.hasPrefix("Access-Control-") })
        }
    }

    func testIdempotentCommandsAndStatus() async throws {
        let control = FakeRecorder()
        let router = APIRouter(port: 8799, token: testToken, control: control)
        let commands: [(String, APICommandResult.Outcome, Bool, APIStatus.State)] = [
            ("split", .notRecording, false, .idle), ("stop", .notRecording, false, .idle),
            ("start", .started, true, .recording), ("start", .alreadyRecording, false, .recording),
            ("split", .split, true, .recording), ("stop", .stopped, true, .idle),
            ("stop", .notRecording, false, .idle)
        ]
        for (command, outcome, changed, state) in commands {
            let response = try await request(router, "/v1/recording/" + command, method: "POST")
            XCTAssertEqual(response.status, 200)
            let result = try JSONDecoder().decode(APICommandResult.self, from: response.data())
            XCTAssertEqual(result.outcome, outcome)
            XCTAssertEqual(result.changed, changed)
            XCTAssertEqual(result.status.state, state)
            if state == .recording {
                let payload = try response.object()
                let status = try XCTUnwrap(payload["status"] as? [String: Any])
                let recording = try XCTUnwrap(status["recording"] as? [String: Any])
                XCTAssertEqual(recording["started_at"] as? String, "2026-12-17T09:00:00Z")
                XCTAssertTrue(recording["title"] is NSNull)
            }
        }
        let status = try await request(router, "/v1/status")
        XCTAssertTrue(try status.object()["recording"] is NSNull)
        XCTAssertTrue(try status.object()["error"] is NSNull)
        await control.setState(.recovering)
        let busy = try await request(router, "/v1/recording/start", method: "POST")
        XCTAssertEqual(busy.status, 409)
        XCTAssertEqual(try busy.object()["outcome"] as? String, "busy")
        await control.setFailure()
        let failed = try await request(router, "/v1/recording/start", method: "POST")
        XCTAssertEqual(failed.status, 409)
        let result = try JSONDecoder().decode(APICommandResult.self, from: failed.data())
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertEqual(result.status.error, "Запуск не удался")
        let wrongMethod = try await request(router, "/v1/recording/start")
        XCTAssertEqual(wrongMethod.headers["Allow"], "POST")
    }

    func testPaginationSearchAndFinalization() async throws {
        let root = try makeRoot()
        let newest = "20261217-120003-all0", brokenMeta = "20261217-120001-bad0"
        let current = "20261217-120004-now0", incomplete = "20261217-120002-inc0"
        let old = root.appendingPathComponent("old")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
        _ = try makeRecording(root, id: testID, title: "Звонок отдела", app: "manual")
        let renamed = try makeRecording(root, id: newest, title: "Zoom Meeting")
        try Data(#"{"schema":1,"title":"Планёрка","updated_at":"2026-12-18T10:00:00Z"}"#.utf8)
            .write(to: renamed.appendingPathComponent("title.json"))
        _ = try makeRecording(root, id: current)
        let partial = try makeRecording(root, id: incomplete, captureStatus: "recording")
        try Data(#"{"status":"finalized","started_at":"не дата","ended_at":null}"#.utf8)
            .write(to: partial.appendingPathComponent("capture.json"))
        let damaged = try makeRecording(root, id: brokenMeta)
        try Data("{".utf8).write(to: damaged.appendingPathComponent("meta.json"))
        _ = try makeRecording(old, id: newest, title: "Дубликат")
        let control = FakeRecorder(folders: [root, old], current: current)
        let router = APIRouter(port: 8799, token: testToken, control: control)

        let first = try await request(router, "/v1/recordings?limit=1").object()
        let firstRecords = try XCTUnwrap(first["recordings"] as? [[String: Any]])
        XCTAssertEqual(firstRecords.compactMap { $0["id"] as? String }, [newest])
        XCTAssertEqual(firstRecords.first?["title"] as? String, "Планёрка")
        XCTAssertEqual(firstRecords.first?["started_at"] as? String, "2026-12-17T09:00:00Z")
        XCTAssertEqual(first["next_before"] as? String, newest)

        let last = try await request(router, "/v1/recordings?limit=2&before=\(newest)").object()
        let lastRecords = try XCTUnwrap(last["recordings"] as? [[String: Any]])
        XCTAssertEqual(lastRecords.compactMap { $0["id"] as? String }, [brokenMeta, testID])
        XCTAssertEqual(lastRecords.first?["app_name"] as? String, "Неизвестно")
        XCTAssertEqual(lastRecords.last?["manual"] as? Bool, true)
        XCTAssertTrue(last["next_before"] is NSNull)

        for search in ["ЗВОНОК", "ZOOM"] {
            let query = try XCTUnwrap(search.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
            let matches = try await request(router, "/v1/recordings?query=\(query)").object()
            let records = try XCTUnwrap(matches["recordings"] as? [[String: Any]])
            XCTAssertEqual(records.compactMap { $0["id"] as? String }, search == "ZOOM" ? [newest, testID] : [testID])
        }
        let invalid = try await request(router, "/v1/recordings?limit=101")
        XCTAssertEqual(invalid.status, 400)
        let active = try await request(router, "/v1/recordings/\(current)/files/mic.m4a")
        XCTAssertEqual(active.status, 409)
        let activeDetail = try await request(router, "/v1/recordings/\(current)")
        XCTAssertEqual(activeDetail.status, 404)
        let unfinished = try await request(router, "/v1/recordings/\(incomplete)")
        XCTAssertEqual(unfinished.status, 404)
    }

    func testSearchAcrossTitlesSummariesAndTranscripts() async throws {
        let root = try makeRoot()
        let ozon = "20261210-100000-oz01", other = "20261201-100000-ot01", current = "20261218-100000-now0"
        let early = "20261101-100000-ea01"
        let a = try makeRecording(root, id: ozon, title: "Планёрка")
        try Data("**Анна** [00:01]: По Ozon ждём склад.\n".utf8).write(to: a.appendingPathComponent("transcript.md"))
        try Data(#"{"schema":1,"results":[{"template":"decisions","service":"x","created_at":"2026-12-10T10:00:00Z","transcript_sha256":"a","text":"- С Ozon решили перенести поставку на январь."}]}"#.utf8)
            .write(to: a.appendingPathComponent("analysis.json"))
        _ = try makeRecording(root, id: other, title: "Созвон с Ozon")
        let e = try makeRecording(root, id: early, title: "Старое")
        try Data("Ozon поставка".utf8).write(to: e.appendingPathComponent("transcript.md"))
        let c = try makeRecording(root, id: current, title: "Ozon сейчас")
        try Data("Ozon".utf8).write(to: c.appendingPathComponent("transcript.md"))
        let router = APIRouter(port: 8799, token: testToken, control: FakeRecorder(folders: [root], current: current))

        let all = try await request(router, "/v1/search?query=ozon").object()
        let hits = try XCTUnwrap(all["results"] as? [[String: Any]])
        XCTAssertEqual(hits.compactMap { ($0["recording"] as? [String: Any])?["id"] as? String }, [ozon, other, early])
        let snippets = try XCTUnwrap(hits.first?["snippets"] as? [[String: Any]])
        XCTAssertEqual(snippets.compactMap { $0["source"] as? String }, ["summary", "transcript"])
        XCTAssertEqual(all["truncated"] as? Bool, false)

        let query = try XCTUnwrap("ОЗОН поставку".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let none = try await request(router, "/v1/search?query=\(query)").object()
        XCTAssertEqual((none["results"] as? [Any])?.count, 0)

        let month = try await request(router, "/v1/search?query=ozon&since=2026-12-01&until=2026-12-09&limit=1").object()
        XCTAssertEqual((month["results"] as? [[String: Any]])?.compactMap { ($0["recording"] as? [String: Any])?["id"] as? String }, [other])
        let limited = try await request(router, "/v1/search?query=ozon&limit=1").object()
        XCTAssertEqual(limited["truncated"] as? Bool, true)

        for bad in ["/v1/search", "/v1/search?query=", "/v1/search?query=x&limit=0", "/v1/search?query=x&since=18.12.2026"] {
            let response = try await request(router, bad)
            XCTAssertEqual(response.status, 400, bad)
        }

        let analysis = try await request(router, "/v1/recordings/\(ozon)/analysis").object()
        let results = try XCTUnwrap(analysis["results"] as? [[String: Any]])
        XCTAssertEqual(results.first?["template"] as? String, "decisions")
        let empty = try await request(router, "/v1/recordings/\(other)/analysis").object()
        XCTAssertEqual((empty["results"] as? [Any])?.count, 0)
        let active = try await request(router, "/v1/recordings/\(current)/analysis")
        XCTAssertEqual(active.status, 409)
    }

    func testLargeCatalogPagination() throws {
        let root = try makeRoot()
        for index in 0..<3_000 {
            let name = String(format: "20261216-%06d-ab12", index)
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name),
                                                    withIntermediateDirectories: false)
        }
        _ = try makeRecording(root, id: testID)
        _ = try makeRecording(root, id: "20261217-120001-ab12")
        let start = ContinuousClock.now
        let catalog = RecordingCatalog(folders: [root], current: nil)
        let page = catalog.page(limit: 1, before: nil, query: nil)
        print("Первая страница среди 3002 папок за \(start.duration(to: .now))")
        XCTAssertEqual(page.recordings.map(\.id), ["20261217-120001-ab12"])
        XCTAssertEqual(page.nextBefore, page.recordings.first?.id)
        let second = catalog.page(limit: 1, before: page.nextBefore, query: nil)
        XCTAssertEqual(second.recordings.map(\.id), [testID])
        XCTAssertNil(second.nextBefore)
    }

    func testFilesWhitelistAndSymlinks() async throws {
        let root = try makeRoot()
        let dir = try makeRecording(root)
        let outside = try makeRecording(root, id: "20261217-100000-ab12")
        let linkID = "20261217-120001-link"
        let linkedRoot = root.appendingPathComponent("псевдоним")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: root)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(linkID), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("transcript.json"),
                                                   withDestinationURL: outside.appendingPathComponent("meta.json"))
        try Data("# Текст\n".utf8).write(to: dir.appendingPathComponent("transcript.md"))
        try Data(#"{"uploaded_at":"2026-12-17T09:12:34Z"}"#.utf8).write(to: dir.appendingPathComponent("upload.json"))
        let router = APIRouter(port: 8799, token: testToken, control: FakeRecorder(folders: [root]))
        let base = "/v1/recordings/" + testID
        let paths = [base + "/files/upload.json", base + "/files/secret", base + "/files/transcript.json",
                     base + "/transcript?format=json", "/v1/recordings/\(linkID)/files/mic.m4a"]
        for path in paths {
            let reply = try await request(router, path)
            XCTAssertEqual(reply.status, 404, path)
        }
        // Саму папку записей выбирает пользователь: она может быть ссылкой.
        let linkedFolder = APIRouter(port: 8799, token: testToken, control: FakeRecorder(folders: [linkedRoot]))
        let visible = try await request(linkedFolder, base + "/files/mic.m4a")
        XCTAssertEqual(visible.status, 200)
        let doubleEncoded = try await request(router, base + "/files/%252e%252e")
        XCTAssertEqual(doubleEncoded.status, 404)
        let detail = try await request(router, base).object()
        XCTAssertEqual(detail["uploaded"] as? Bool, true)
        XCTAssertEqual(detail["has_transcript"] as? Bool, true)
        XCTAssertNil(detail["path"])
        let transcript = try await request(router, base + "/transcript?format=md")
        XCTAssertEqual(transcript.status, 200)
        XCTAssertEqual(try transcript.data(), Data("# Текст\n".utf8))
        try FileManager.default.removeItem(at: dir.appendingPathComponent("mic.m4a"))
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("mic.m4a"),
                                                   withDestinationURL: outside.appendingPathComponent("mic.m4a"))
        let linkedTrack = try await request(router, base)
        XCTAssertEqual(linkedTrack.status, 404)
    }

    func testRangeResolution() async throws {
        let root = try makeRoot()
        _ = try makeRecording(root)
        let router = APIRouter(port: 8799, token: testToken, control: FakeRecorder(folders: [root]))
        let path = "/v1/recordings/\(testID)/files/mic.m4a"
        let ranges = [("bytes=1-3", "123", "bytes 1-3/10"), ("bytes=7-", "789", "bytes 7-9/10"),
                      ("bytes=-2", "89", "bytes 8-9/10"), ("bytes=8-999999999999999999999", "89", "bytes 8-9/10"),
                      ("bytes=-20", "0123456789", "bytes 0-9/10")]
        for (range, expected, contentRange) in ranges {
            let reply = try await request(router, path, headers: "Range: \(range)\r\n")
            XCTAssertEqual(reply.status, 206)
            XCTAssertEqual(reply.headers["Content-Range"], contentRange)
            XCTAssertEqual(try reply.data(), Data(expected.utf8))
        }
        for range in ["bytes=10-", "bytes=-0", "bytes=3-2", "bytes=0-1,4-5", "other=0-1", "bytes=+1-2"] {
            let reply = try await request(router, path, headers: "Range: \(range)\r\n")
            XCTAssertEqual(reply.status, 416)
            XCTAssertEqual(reply.headers["Content-Range"], "bytes */10")
        }
        XCTAssertNil(HTTPRange.resolve("bytes=0-", size: 0))
    }

    func testServiceFilesModesAndPID() async throws {
        let root = try makeRoot()
        let files = APIFiles(root: root)
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 { group.addTask { try files.loadOrCreateToken() } }
            var tokens = Set<String>()
            for try await token in group { tokens.insert(token) }
            return tokens
        }
        let token = try XCTUnwrap(tokens.first)
        XCTAssertEqual(tokens.count, 1)
        XCTAssertTrue(token.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil)
        let tokenFile = files.directory.appendingPathComponent("token")
        let endpoint = files.directory.appendingPathComponent("endpoint.json")
        XCTAssertEqual(try permissions(files.directory), 0o700)
        XCTAssertEqual(try permissions(tokenFile), 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tokenFile.path)
        XCTAssertEqual(try files.loadOrCreateToken(), token)
        XCTAssertEqual(try permissions(tokenFile), 0o600)
        try files.writeEndpoint(port: 9999, pid: 123)
        try files.writeEndpoint(port: 4321, pid: 456)
        files.removeEndpoint(pid: 123)
        XCTAssertEqual(try permissions(endpoint), 0o600)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: endpoint)) as? [String: Int])
        XCTAssertEqual(obj, ["schema": 1, "port": 4321, "pid": 456])
        files.removeEndpoint(pid: 456)
        XCTAssertFalse(FileManager.default.fileExists(atPath: endpoint.path))
        XCTAssertEqual(try files.loadOrCreateToken(), token)
    }

    func testServiceFilesRefuseSymlinks() throws {
        let fm = FileManager.default
        let root = try makeRoot()
        let files = APIFiles(root: root)
        let target = root.appendingPathComponent("target")
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: files.directory, withDestinationURL: target)
        XCTAssertThrowsError(try files.loadOrCreateToken())
        XCTAssertThrowsError(try files.writeEndpoint(port: 8799, pid: 123))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.path), [])
        try fm.removeItem(at: files.directory)
        try fm.createDirectory(at: files.directory, withIntermediateDirectories: false)
        let tokenFile = files.directory.appendingPathComponent("token")
        let endpoint = files.directory.appendingPathComponent("endpoint.json")
        let outside = target.appendingPathComponent("data")
        let original = Data(#"{"schema":1,"port":4321,"pid":123}"#.utf8)
        try original.write(to: outside)
        try fm.createSymbolicLink(at: tokenFile, withDestinationURL: outside)
        try fm.createSymbolicLink(at: endpoint, withDestinationURL: outside)
        XCTAssertThrowsError(try files.loadOrCreateToken())
        XCTAssertThrowsError(try files.writeEndpoint(port: 8799, pid: 456))
        files.removeEndpoint(pid: 123)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: endpoint.path), outside.path)
        XCTAssertEqual(try Data(contentsOf: outside), original)
    }

    private func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    private func parse(_ raw: String) throws -> HTTPRequest {
        var parser = HTTPParser()
        return try XCTUnwrap(parser.receive(Data(raw.utf8)))
    }

    private func assertInvalid(_ raw: String, _ expected: HTTPError = .badRequest,
                               file: StaticString = #filePath, line: UInt = #line) {
        var parser = HTTPParser()
        XCTAssertThrowsError(try parser.receive(Data(raw.utf8)), file: file, line: line) {
            XCTAssertEqual($0 as? HTTPError, expected, file: file, line: line)
        }
    }

    private func request(_ router: APIRouter, _ path: String, method: String = "GET",
                         headers: String = "") async throws -> HTTPResponse {
        let raw = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:8799\r\nAuthorization: Bearer \(testToken)\r\n"
        return await router.response(to: try parse(raw + headers + "\r\n"))
    }

    func makeRoot() throws -> URL {
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["CALLRECORDER_HOME"])
        let root = URL(fileURLWithPath: home).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func makeRecording(_ root: URL, id: String = testID, title: String = "Созвон",
                       app: String = "us.zoom.xos", captureStatus: String = "finalized") throws -> URL {
        let dir = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let start = "2026-12-17T12:00:00+03:00", end = "2026-12-17T12:01:00+03:00"
        let fields = ["started_at": start, "ended_at": end]
        let capture = fields.merging(["status": captureStatus]) { _, new in new }
        let meta = fields.merging(["recording_id": id, "window_title": title, "app_name": "Zoom", "app": app]) { _, new in new }
        var values: [String: Any] = meta
        values["duration_sec"] = 60
        try JSONSerialization.data(withJSONObject: capture).write(to: dir.appendingPathComponent("capture.json"))
        try JSONSerialization.data(withJSONObject: values).write(to: dir.appendingPathComponent("meta.json"))
        try Data("0123456789".utf8).write(to: dir.appendingPathComponent("mic.m4a"))
        try Data("abcdefghij".utf8).write(to: dir.appendingPathComponent("system.m4a"))
        return dir
    }
}

private extension HTTPResponse {
    func data() throws -> Data {
        switch body {
        case .data(let data): return data
        case .file(let file, let offset, let length): return try file.read(offset: offset, count: Int(length))
        }
    }

    func object() throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data()) as? [String: Any])
    }
}

actor FakeRecorder: RecorderControl {
    private var state: APIStatus.State
    private var current: String?
    private var error: String?
    private var fail = false
    private let folders: [URL]

    init(folders: [URL] = [], current: String? = nil) {
        self.folders = folders
        self.current = current
        state = current == nil ? .idle : .recording
    }

    func status() -> APIStatus {
        APIStatus(state: state, autoRecord: true, recording: current.map {
            .init(id: $0, startedAt: "2026-12-17T12:00:00+03:00", manual: true, sourceName: "Zoom", title: nil)
        }, error: error, appVersion: "1.0")
    }

    func recordingFolders() -> [URL] { folders }
    func setState(_ value: APIStatus.State) { state = value }
    func setFailure() { fail = true; state = .idle }

    func perform(_ command: APICommand) -> APICommandResult {
        let outcome: APICommandResult.Outcome
        let changed: Bool
        if state == .saving || state == .recovering {
            return .init(outcome: .busy, changed: false, status: status())
        }
        if fail {
            error = "Запуск не удался"
            return .init(outcome: .failed, changed: false, status: status())
        }
        switch (command, state) {
        case (.start, .idle):
            current = testID
            state = .recording
            (outcome, changed) = (.started, true)
        case (.start, _): (outcome, changed) = (.alreadyRecording, false)
        case (.stop, .recording):
            current = nil
            state = .idle
            (outcome, changed) = (.stopped, true)
        case (.split, .recording):
            current = "20261217-120001-ab12"
            (outcome, changed) = (.split, true)
        default: (outcome, changed) = (.notRecording, false)
        }
        return .init(outcome: outcome, changed: changed, status: status())
    }
}
