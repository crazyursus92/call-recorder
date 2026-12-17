import XCTest
import DetectKit
import UploadKit
@testable import CallRecorder

@MainActor
final class PublicStatusTests: XCTestCase {
    private var root: URL!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var current = PublicInput.idle
    private var notes: [String] = []

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cr-public-\(UUID().uuidString)")
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        current = .idle
        notes = []
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func make(enabled: Bool = true, prefs: DiagnosticPreferences? = nil,
                      input: (() -> PublicInput)? = nil) -> (PublicStatusPublisher, DiagnosticPreferences) {
        let p = prefs ?? DiagnosticPreferences(values: [Keys.publicStatus: enabled])
        let pub = PublicStatusPublisher(root: root, prefs: p, input: input ?? { [unowned self] in current },
                                        now: { [unowned self] in clock }, pid: 4242, version: "0.1.0",
                                        notify: { [unowned self] in notes.append($0) })
        return (pub, p)
    }

    private func status(_ pub: PublicStatusPublisher) throws -> [String: Any] {
        let data = try Data(contentsOf: pub.statusURL)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func events(_ pub: PublicStatusPublisher) -> [[String: Any]] {
        guard let text = try? String(contentsOf: pub.eventsURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    private func types(_ pub: PublicStatusPublisher) -> [String] { events(pub).compactMap { $0["type"] as? String } }

    private func upload(_ id: String, _ state: UploadState, error: String? = nil) -> UploadItemStatus {
        UploadItemStatus(recordingId: id, state: state, bytesSent: 0, bytesTotal: 10, attempts: 0, lastError: error,
                         nextRetryAt: nil)
    }

    // MARK: Схема и атомарность

    func testSchemaAtomicWriteAndPermissions() throws {
        let (pub, _) = make()
        pub.start()
        let s = try status(pub)
        XCTAssertEqual(s["schema"] as? Int, 1)
        XCTAssertEqual(s["pid"] as? Int, 4242)
        XCTAssertEqual(s["app_version"] as? String, "0.1.0")
        XCTAssertEqual(s["state"] as? String, "idle")
        XCTAssertEqual(s["auto_record"] as? Bool, false)
        XCTAssertTrue(s["recording"] is NSNull)
        XCTAssertTrue(s["last_recording"] is NSNull)
        XCTAssertTrue(s["error"] is NSNull)
        XCTAssertEqual(s["updated_at"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual(s["heartbeat_at"] as? String, "2027-01-15T08:00:00Z")
        let up = try XCTUnwrap(s["upload"] as? [String: Any])
        XCTAssertEqual(Set(up.keys), ["enabled", "pending", "uploading", "last_error", "last_uploaded", "last_uploaded_at"])
        XCTAssertEqual(up["enabled"] as? Bool, true)
        XCTAssertEqual(up["pending"] as? Int, 0)

        let fm = FileManager.default
        let perms = try fm.attributesOfItem(atPath: pub.statusURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o644)
        XCTAssertEqual(try fm.attributesOfItem(atPath: pub.eventsURL.path)[.posixPermissions] as? Int, 0o644)
        XCTAssertEqual(try fm.attributesOfItem(atPath: pub.statusURL.path)[.type] as? FileAttributeType, .typeRegular)
        // После rename временных файлов не остаётся.
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: pub.directory.path).sorted(), ["events.jsonl", "status.json"])
        XCTAssertEqual(types(pub), ["app_started"])
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes.first, String(decoding: try Data(contentsOf: pub.statusURL), as: UTF8.self))
    }

    func testWritesOnlyOnChangeAndHeartbeatKeepsUpdatedAt() throws {
        let (pub, _) = make()
        pub.start()
        let first = try Data(contentsOf: pub.statusURL)
        clock += 5
        pub.update()                                    // ничего не изменилось
        XCTAssertEqual(try Data(contentsOf: pub.statusURL), first)
        XCTAssertEqual(notes.count, 1)

        clock += 30
        pub.heartbeat()
        var s = try status(pub)
        XCTAssertEqual(s["updated_at"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual(s["heartbeat_at"] as? String, "2027-01-15T08:00:35Z")
        XCTAssertEqual(notes.count, 1, "heartbeat не рассылает уведомление")

        current.autoRecord = true
        clock += 1
        pub.update()
        s = try status(pub)
        XCTAssertEqual(s["auto_record"] as? Bool, true)
        XCTAssertEqual(s["updated_at"] as? String, "2027-01-15T08:00:36Z")
        XCTAssertEqual(notes.count, 2)
    }

    // MARK: Переходы → события (через настоящий контроллер)

    func testRecordingLifecycleWithController() throws {
        let h = try Harness()
        h.boot()
        h.micClients = [MicClient(pid: 77, processBundleID: "ru.yandex.desktop.telemost",
                                  appBundleID: "ru.yandex.desktop.telemost", appName: "Yandex Telemost")]
        root = h.root
        let ctrl = h.controller!
        let (pub, _) = make(input: { PublicInput.from(ctrl, autoRecord: false) })
        pub.observe()
        pub.start()

        h.controller.toggleManually()
        var s = try status(pub)
        XCTAssertEqual(s["state"] as? String, "recording")
        let rec = try XCTUnwrap(s["recording"] as? [String: Any])
        let id = try XCTUnwrap(rec["id"] as? String)
        XCTAssertEqual(rec["manual"] as? Bool, true)
        XCTAssertEqual(rec["source_app"] as? String, "ru.yandex.desktop.telemost")
        XCTAssertEqual(rec["source_name"] as? String, "Yandex Telemost")
        XCTAssertEqual(rec["title"] as? String, "Weekly sync")
        XCTAssertEqual(rec["speaker_tracking"] as? Bool, false)
        XCTAssertNotNil(rec["started_at"] as? String)

        clock += 3663
        h.controller.toggleManually()                  // → saving
        XCTAssertEqual(try status(pub)["state"] as? String, "saving")
        h.exec.drain()                                 // → idle
        s = try status(pub)
        XCTAssertEqual(s["state"] as? String, "idle")
        XCTAssertTrue(s["recording"] is NSNull)
        let last = try XCTUnwrap(s["last_recording"] as? [String: Any])
        XCTAssertEqual(last["id"] as? String, id)
        XCTAssertNotNil(last["duration_sec"] as? Int)

        XCTAssertEqual(types(pub), ["app_started", "recording_started", "recording_stopped", "saved"])
        let ev = events(pub)
        XCTAssertEqual(ev[1]["id"] as? String, id)
        XCTAssertEqual(ev[1]["source_app"] as? String, "ru.yandex.desktop.telemost")
        XCTAssertEqual(ev[2]["id"] as? String, id)
        XCTAssertNotNil(ev[2]["duration_sec"] as? Int)
        XCTAssertNotNil(ev.allSatisfy { $0["ts"] is String } ? true : nil)

        // В публичных файлах нет путей к данным.
        let all = try String(contentsOf: pub.statusURL, encoding: .utf8) + (try String(contentsOf: pub.eventsURL, encoding: .utf8))
        XCTAssertFalse(all.contains(h.root.path))
        XCTAssertFalse(all.contains(".m4a"))
    }

    /// Выгрузка выключена: upload.enabled=false, ошибок выгрузки и событий upload_* нет.
    func testUploadDisabledField() throws {
        let (pub, _) = make()
        current.uploadEnabled = false
        pub.start()
        let up = try XCTUnwrap(try status(pub)["upload"] as? [String: Any])
        XCTAssertEqual(up["enabled"] as? Bool, false)
        XCTAssertEqual(up["pending"] as? Int, 0)
        XCTAssertTrue(up["last_error"] is NSNull)
        current.uploadEnabled = true
        pub.update()
        XCTAssertEqual(try XCTUnwrap(try status(pub)["upload"] as? [String: Any])["enabled"] as? Bool, true)
        XCTAssertFalse(events(pub).contains { ($0["type"] as? String)?.hasPrefix("upload_") == true })
    }

    func testRecordingStoppedDurationFromStartedAt() throws {
        let (pub, _) = make()
        pub.start()
        current = PublicInput(phase: "recording", autoRecord: true,
                              recording: .init(id: "r1", startedAt: clock, manual: false, sourceApp: "us.zoom.xos",
                                               sourceName: "zoom.us", title: nil, speakerTracking: true),
                              uploads: [], error: nil)
        pub.update()
        clock += 3663
        current.phase = "saving"; current.recording = nil
        pub.update()
        current.phase = "idle"
        pub.update()
        let ev = events(pub)
        XCTAssertEqual(ev.map { $0["type"] as? String }, ["app_started", "recording_started", "recording_stopped", "saved"])
        XCTAssertEqual(ev[2]["duration_sec"] as? Int, 3663)
        let last = try XCTUnwrap(try status(pub)["last_recording"] as? [String: Any])
        XCTAssertEqual(last["duration_sec"] as? Int, 3663)
        XCTAssertEqual(last["ended_at"] as? String, "2027-01-15T09:01:03Z")
    }

    func testErrorStateEventAndSanitizedMessage() throws {
        let (pub, _) = make()
        pub.start()
        current.error = "Ошибка при остановке записи: файл /Users/someone/Library/Application Support/CallRecorder/recordings/x/mic.m4a не найден"
        pub.update()
        let s = try status(pub)
        XCTAssertEqual(s["state"] as? String, "error")
        let msg = try XCTUnwrap(s["error"] as? String)
        XCTAssertFalse(msg.contains("/Users"))
        XCTAssertFalse(msg.contains("mic.m4a"))
        XCTAssertTrue(msg.hasPrefix("Ошибка при остановке записи"))
        XCTAssertEqual(types(pub), ["app_started", "error"])
        pub.update()                                   // та же ошибка — без повторного события
        XCTAssertEqual(types(pub), ["app_started", "error"])
    }

    func testUploadTransitions() throws {
        current.uploads = [upload("20261201-100000-aaaa", .done), upload("20261202-100000-bbbb", .done)]
        let (pub, _) = make()
        pub.start()
        var up = try XCTUnwrap(try status(pub)["upload"] as? [String: Any])
        XCTAssertEqual(up["last_uploaded"] as? String, "20261202-100000-bbbb", "базовая линия без событий")
        XCTAssertTrue(up["last_uploaded_at"] is NSNull)
        XCTAssertEqual(types(pub), ["app_started"])

        let id = "20261209-120000-cccc"
        current.uploads.append(upload(id, .pending)); pub.update()
        current.uploads[2] = upload(id, .uploading); pub.update()
        up = try XCTUnwrap(try status(pub)["upload"] as? [String: Any])
        XCTAssertEqual(up["pending"] as? Int, 1)
        XCTAssertEqual(up["uploading"] as? String, id)
        current.uploads[2] = upload(id, .waitingRetry, error: "PUT /Users/me/rec/mic.m4a: timeout"); pub.update()
        up = try XCTUnwrap(try status(pub)["upload"] as? [String: Any])
        XCTAssertTrue(up["uploading"] is NSNull)
        XCTAssertEqual(up["last_error"] as? String, "PUT …: timeout")
        current.uploads[2] = upload(id, .uploading); pub.update()
        clock += 10
        current.uploads[2] = upload(id, .done); pub.update()
        up = try XCTUnwrap(try status(pub)["upload"] as? [String: Any])
        XCTAssertEqual(up["pending"] as? Int, 0)
        XCTAssertEqual(up["last_uploaded"] as? String, id)
        XCTAssertEqual(up["last_uploaded_at"] as? String, "2027-01-15T08:00:10Z")
        XCTAssertTrue(up["last_error"] is NSNull)
        XCTAssertEqual(types(pub), ["app_started", "upload_started", "upload_failed", "upload_started", "upload_done"])
        XCTAssertEqual(events(pub)[2]["message"] as? String, "PUT …: timeout")
    }

    func testStopWritesStoppedAndPersistsAcrossRestart() throws {
        let (pub, prefs) = make()
        pub.start()
        current = PublicInput(phase: "recording", autoRecord: false,
                              recording: .init(id: "r9", startedAt: clock, manual: true, sourceApp: nil,
                                               sourceName: "Вручную", title: nil, speakerTracking: false),
                              uploads: [upload("r8", .uploading)], error: nil)
        pub.update()
        clock += 60
        current = .idle
        current.uploads = [upload("r8", .done)]
        pub.update()
        pub.stop()
        XCTAssertEqual(try status(pub)["state"] as? String, "stopped")
        XCTAssertEqual(types(pub).last, "app_stopped")

        // Новый процесс: last_recording и last_uploaded из прошлого status.json, без лишних событий.
        let (pub2, _) = make(prefs: prefs)
        pub2.start()
        let s = try status(pub2)
        XCTAssertEqual(s["state"] as? String, "idle")
        XCTAssertEqual((s["last_recording"] as? [String: Any])?["id"] as? String, "r9")
        XCTAssertEqual((s["last_recording"] as? [String: Any])?["duration_sec"] as? Int, 60)
        XCTAssertEqual((s["upload"] as? [String: Any])?["last_uploaded"] as? String, "r8")
        XCTAssertEqual(types(pub2).last, "app_started")
    }

    // MARK: Ротация и настройка

    func testEventsRotationKeepsOneCopy() throws {
        let (pub, _) = make()
        pub.start()
        let big = Data(repeating: 0x41, count: PublicStatusFormat.eventsLimit)
        try big.write(to: pub.eventsURL)
        current.autoRecord = true
        current.error = "e1"; pub.update()            // событие error → ротация
        let fm = FileManager.default
        XCTAssertEqual(try fm.attributesOfItem(atPath: pub.rotatedEventsURL.path)[.size] as? Int, big.count)
        XCTAssertEqual(types(pub), ["error"])
        // Вторая ротация заменяет единственную копию.
        try big.write(to: pub.eventsURL)
        current.error = "e2"; pub.update()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: pub.directory.path).sorted(),
                       ["events.1.jsonl", "events.jsonl", "status.json"])
        XCTAssertEqual(try fm.attributesOfItem(atPath: pub.rotatedEventsURL.path)[.size] as? Int, big.count)
        XCTAssertEqual(types(pub), ["error"])
    }

    func testDisabledSettingWritesNothingAndToggles() throws {
        let (pub, prefs) = make(enabled: false)
        pub.start()
        pub.heartbeat()
        pub.update()
        XCTAssertFalse(FileManager.default.fileExists(atPath: pub.directory.path), "нет файлов при выключенной настройке")
        XCTAssertTrue(notes.isEmpty)

        prefs.set(true, forKey: Keys.publicStatus); pub.update()
        XCTAssertTrue(FileManager.default.fileExists(atPath: pub.statusURL.path))
        prefs.set(false, forKey: Keys.publicStatus); pub.update()
        XCTAssertFalse(FileManager.default.fileExists(atPath: pub.statusURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pub.eventsURL.path))
        XCTAssertFalse(pub.active)
    }

    func testDefaultSettingIsOn() {
        let prefs = DiagnosticPreferences()
        AppSettings.registerDefaults(preferences: prefs)
        XCTAssertTrue(prefs.bool(forKey: Keys.publicStatus))
    }
}
