import XCTest
import APIKit
@testable import CallRecorder

/// Весь путь: настоящая программа callrec-mcp → HTTP на 127.0.0.1 → APIService → RecorderController (захват звука поддельный).
@MainActor
final class APIEndToEndTests: XCTestCase {
    private let id = "20261217-090000-ab12"

    private func makeService(_ h: Harness, port: Int) -> (APIService, DiagnosticPreferences) {
        let prefs = DiagnosticPreferences()
        prefs.set(true, forKey: Keys.apiEnabled)
        prefs.set(port, forKey: Keys.apiPort)
        let control = RecorderAPIControl(controller: h.controller, autoRecord: { false }, previousFolder: { nil }, settle: 0.1, saveWait: 0.1)
        return (APIService(control: control, files: APIFiles(root: h.root), preferences: prefs, report: { _ in }), prefs)
    }

    /// Свободный порт: занять любой и отпустить.
    private func freePort(_ h: Harness) async throws -> Int {
        let control = RecorderAPIControl(controller: h.controller, autoRecord: { false }, previousFolder: { nil })
        let probe = APIServer(port: 0, token: "t", control: control)
        let port = try await probe.start()
        probe.stop()
        return Int(port)
    }

    private func call(_ h: Harness, _ tools: [(String, [String: Any])]) async throws -> [[String: Any]] {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("callrec-mcp")
        var lines = [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
                     #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#]
        for (i, tool) in tools.enumerated() {
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": i + 1, "method": "tools/call",
                                                                   "params": ["name": tool.0, "arguments": tool.1]])
            lines.append(String(decoding: data, as: UTF8.self))
        }
        let input = Data((lines.joined(separator: "\n") + "\n").utf8)
        let root = h.root
        let output = try await Task.detached { () -> Data in
            let process = Process(), stdin = Pipe(), stdout = Pipe()
            process.executableURL = binary
            process.environment = ["CALLRECORDER_HOME": root.path]
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            stdin.fileHandleForWriting.write(input)
            try stdin.fileHandleForWriting.close()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return data
        }.value
        let replies = try output.split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }.sorted { ($0["id"] as? Int ?? -1) < ($1["id"] as? Int ?? -1) }
        XCTAssertEqual(replies.count, tools.count + 1)
        XCTAssertEqual((replies[0]["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
        return try replies.dropFirst().map { try XCTUnwrap($0["result"] as? [String: Any]) }
    }

    func testWholePath() async throws {
        let h = try Harness()
        h.boot()
        let dir = h.recordings.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let audio = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0) })
        let files: [String: Data] = [
            "mic.m4a": audio, "system.m4a": Data("s".utf8), "transcript.md": Data("# Планёрка\nПривет".utf8),
            "capture.json": Data(#"{"status":"finalized","started_at":"2026-12-17T06:00:00Z","ended_at":"2026-12-17T06:01:00Z"}"#.utf8),
        ]
        for (name, data) in files { try data.write(to: dir.appendingPathComponent(name)) }
        let target = h.root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        let (service, prefs) = makeService(h, port: try await freePort(h))
        defer { service.stop() }
        service.apply()
        await service.startTask?.value
        XCTAssertNil(service.error)

        let r = try await call(h, [("recording_status", [:]), ("start_recording", [:]), ("start_recording", [:]),
                                   ("stop_recording", [:]), ("split_recording", [:]), ("list_recordings", [:]),
                                   ("get_transcript", ["id": id, "offset": 2, "limit": 8]),
                                   ("save_recording_file", ["id": id, "name": "mic.m4a", "directory": target.path])])
        func body(_ i: Int) -> [String: Any] { r[i]["structuredContent"] as? [String: Any] ?? [:] }
        XCTAssertEqual(body(0)["state"] as? String, "idle")
        XCTAssertEqual(body(1)["outcome"] as? String, "started")
        XCTAssertEqual(body(2)["outcome"] as? String, "already_recording")
        XCTAssertEqual(body(3)["outcome"] as? String, "stopped")
        XCTAssertEqual(r[4]["isError"] as? Bool, true, "идёт сохранение — busy")
        XCTAssertEqual(h.captures.count, 1)
        XCTAssertEqual((body(5)["recordings"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, [id])
        XCTAssertEqual(body(6)["text"] as? String, "Планёрка")
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("\(id)-mic.m4a")), audio)

        prefs.set(false, forKey: Keys.apiEnabled)
        service.apply()
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("api/endpoint.json").path))
        let off = try await call(h, [("recording_status", [:])])
        XCTAssertEqual(off[0]["isError"] as? Bool, true)
    }

    /// Быстрое «выключить и включить» не должно ловить ещё не освобождённый порт.
    func testQuickOffOn() async throws {
        let h = try Harness()
        h.boot()
        let (service, prefs) = makeService(h, port: try await freePort(h))
        defer { service.stop() }
        for on in [true, false, true, false, true, false, true] {
            prefs.set(on, forKey: Keys.apiEnabled)
            service.apply()
            if on { await service.startTask?.value }
            XCTAssertNil(service.error)
        }
    }
}
