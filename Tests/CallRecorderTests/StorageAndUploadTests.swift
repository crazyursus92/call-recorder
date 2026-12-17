import XCTest
import DetectKit
import ProcessingLock
import UploadKit
@testable import CallRecorder

/// Папка записей, перенос записей, необязательная выгрузка в S3.
@MainActor
final class StorageAndUploadTests: XCTestCase {
    private var temp: URL!

    override func setUp() async throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("cr-storage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: temp) }

    // MARK: Выгрузка выключена

    func testUploadsDisabledNoQueueNoEnqueueNoErrors() throws {
        let h = try Harness()
        h.settings.s3Upload = false
        _ = try h.makeRecording("20261205-143012-aaaa")
        h.boot()
        XCTAssertFalse(h.queue.started, "очередь не запускается")
        XCTAssertTrue(h.queue.enqueued.isEmpty, "recovery не ставит в очередь")
        XCTAssertEqual(h.controller.uploadDisabledReason, "Выгрузка выключена")
        h.queue.onChange?([UploadItemStatus(recordingId: "x", state: .failed, bytesSent: 0, bytesTotal: 1, attempts: 1,
                                            lastError: "Нет доступа", nextRetryAt: nil)])
        XCTAssertTrue(h.controller.uploadSnapshot().isEmpty, "ошибок выгрузки не показываем")

        h.controller.toggleManually()
        h.controller.toggleManually()
        h.exec.drain()
        XCTAssertTrue(h.queue.enqueued.isEmpty, "сохранённая запись не встаёт в очередь")
        XCTAssertNotNil(h.controller.lastSavedRecording)
        let pub = PublicInput.from(h.controller, autoRecord: false)
        XCTAssertFalse(pub.uploadEnabled)
        XCTAssertTrue(pub.uploads.isEmpty)
    }

    func testNoKeysMeansDisabledEvenIfSwitchOn() throws {
        let h = try Harness()
        h.creds = nil
        h.boot()
        XCTAssertFalse(h.queue.started)
        XCTAssertEqual(h.controller.uploadDisabledReason, "Выгрузка выключена: S3 не настроен")
        let status = ControlStatus.make(from: h.controller, autoRecord: false, hotkeys: true)
        XCTAssertEqual(status.upload, "Выгрузка выключена: S3 не настроен")
        XCTAssertFalse(status.canRetry)
    }

    func testTurningOffSuspendsAndOnEnqueuesPending() throws {
        let h = try Harness()
        h.boot()
        XCTAssertTrue(h.queue.started)
        h.settings.s3Upload = false
        h.controller.settingsChanged()
        XCTAssertEqual(h.queue.suspends, 1)
        _ = try h.makeRecording("20261205-143012-bbbb")
        _ = try h.makeRecording("20261205-143013-cccc", uploadJSON: #"{"recording_id":"x","uploaded_at":"2026-12-05T12:00:00Z"}"#)
        h.settings.s3Upload = true
        h.controller.settingsChanged()
        h.exec.drain()
        XCTAssertTrue(h.queue.started)
        XCTAssertEqual(h.queue.enqueued, ["20261205-143012-bbbb"], "только невыгруженные (по upload.json)")
    }

    /// «Только новые»: прошлые записи не встают в очередь и убираются из сохранённой очереди.
    func testOnlyNewSkipsPastRecordings() throws {
        let h = try Harness()
        h.settings.s3Upload = false
        h.boot()
        _ = try h.makeRecording("20261205-143012-dddd")   // started_at 2026-12-05T14:30:12+03:00
        h.queue.statusList = [UploadItemStatus(recordingId: "20261201-100000-eeee", state: .pending, bytesSent: 0,
                                               bytesTotal: 1, attempts: 0, lastError: nil, nextRetryAt: nil)]
        h.settings.s3Upload = true
        h.settings.s3UploadSince = Date(timeIntervalSince1970: 1_900_000_000)
        h.controller.settingsChanged()
        h.exec.drain()
        XCTAssertTrue(h.queue.enqueued.isEmpty)
        XCTAssertEqual(h.queue.discarded, ["20261201-100000-eeee"])
    }

    func testDefaultMigration() {
        let fresh = DiagnosticPreferences()
        AppSettings.migrateUploadDefault(preferences: fresh, configured: false)
        XCTAssertFalse(AppSettings.s3UploadEnabled(preferences: fresh), "новый пользователь без ключей — выключено")
        let existing = DiagnosticPreferences()
        AppSettings.migrateUploadDefault(preferences: existing, configured: true)
        XCTAssertTrue(AppSettings.s3UploadEnabled(preferences: existing), "у настроенного пользователя выгрузка не пропадает")
        let chose = DiagnosticPreferences(values: [Keys.s3Upload: false])
        AppSettings.migrateUploadDefault(preferences: chose, configured: true)
        XCTAssertFalse(AppSettings.s3UploadEnabled(preferences: chose), "явный выбор не перезаписывается")
    }

    // MARK: Папка записей

    func testCustomFolderReceivesNewRecordings() throws {
        let h = try Harness()
        let folder = temp.appendingPathComponent("Calls", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        h.settings.recordingsFolder = folder
        h.boot()
        XCTAssertNil(h.controller.storageError)
        h.controller.toggleManually()
        let dir = try XCTUnwrap(h.controller.session?.directory)
        XCTAssertEqual(dir.deletingLastPathComponent().standardizedFileURL.path, folder.standardizedFileURL.path)
        h.controller.toggleManually(); h.exec.drain()
        XCTAssertEqual(h.queue.directories[dir.lastPathComponent], dir)
        XCTAssertEqual(h.queue.cleanupFolders.first?.path, folder.path, "чистка по сроку — в выбранной папке")
    }

    /// Отключённый диск: понятная ошибка, запись не начинается, папка не создаётся и не подменяется.
    func testMissingCustomFolderIsAnErrorNotFallback() throws {
        let h = try Harness()
        let folder = temp.appendingPathComponent("Volume/Calls", isDirectory: true)
        h.settings.recordingsFolder = folder
        h.boot()
        let error = try XCTUnwrap(h.controller.storageError)
        XCTAssertTrue(error.contains("Папка записей недоступна"), error)
        XCTAssertEqual(h.controller.displayError, error)
        XCTAssertEqual(PublicInput.from(h.controller, autoRecord: false).error, error)
        h.controller.toggleManually()
        XCTAssertFalse(h.controller.isRecording)
        XCTAssertTrue(h.captures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "недоступную папку не создаём")
        XCTAssertTrue((try FileManager.default.contentsOfDirectory(atPath: h.recordings.path)).isEmpty,
                      "в папку по умолчанию молча не пишем")

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)   // диск вернулся
        h.controller.toggleManually()
        XCTAssertTrue(h.controller.isRecording)
        XCTAssertNil(h.controller.storageError)
    }

    func testFolderSettingHelpers() {
        let prefs = DiagnosticPreferences(values: [Keys.recordingsFolder: temp.path + "/A"])
        XCTAssertNil(AppSettings.customRecordingsFolder(preferences: prefs, overridden: true), "CALLRECORDER_HOME главнее")
        XCTAssertEqual(AppSettings.customRecordingsFolder(preferences: prefs, overridden: false)?.path, temp.path + "/A")
        prefs.set(AppSettings.defaultRecordingsFolder.path, forKey: Keys.recordingsFolder)
        XCTAssertNil(AppSettings.customRecordingsFolder(preferences: prefs, overridden: false), "путь по умолчанию = не своя папка")
        prefs.set(temp.path + "/A", forKey: Keys.recordingsFolder)
        prefs.set(temp.path + "/A", forKey: Keys.recordingsFolderPrevious)
        XCTAssertNil(AppSettings.previousRecordingsFolder(preferences: prefs, overridden: false), "совпадает с текущей")
        prefs.set(temp.path + "/B", forKey: Keys.recordingsFolderPrevious)
        XCTAssertEqual(AppSettings.previousRecordingsFolder(preferences: prefs, overridden: false)?.path, temp.path + "/B")
    }

    func testFolderChoiceRejectsNestedAndServiceFolders() {
        let root = temp.appendingPathComponent("AppSupport")
        let def = root.appendingPathComponent("recordings")
        let cur = temp.appendingPathComponent("Calls")
        func check(_ u: URL) -> FolderChoice { FolderChoice.check(new: u, current: cur, dataRoot: root, defaultFolder: def) }
        XCTAssertEqual(check(cur), .same)
        XCTAssertEqual(check(def), .ok(def, isDefault: true))
        if case .invalid = check(cur.appendingPathComponent("sub")) {} else { XCTFail("внутри текущей") }
        if case .invalid = check(temp) {} else { XCTFail("содержит текущую") }
        if case .invalid = check(root) {} else { XCTFail("служебная папка") }
        if case .invalid = check(root.appendingPathComponent("public")) {} else { XCTFail("внутри служебной") }
        guard case .ok(let other, false) = check(temp.appendingPathComponent("Other")) else { return XCTFail("обычная папка") }
        XCTAssertEqual(other.lastPathComponent, "Other")
    }

    func testRussianPlural() {
        XCTAssertEqual(RussianPlural.pastRecords(1), "1 прошлую запись")
        XCTAssertEqual(RussianPlural.pastRecords(3), "3 прошлые записи")
        XCTAssertEqual(RussianPlural.pastRecords(11), "11 прошлых записей")
        XCTAssertEqual(RussianPlural.records(22), "22 записи")
        XCTAssertEqual(RussianPlural.records(25), "25 записей")
    }

    // MARK: Перенос

    func testMigrationMovesWholeDirectoriesSkipsActiveAndBusy() throws {
        let h = try Harness()
        let newFolder = temp.appendingPathComponent("New", isDirectory: true)
        try FileManager.default.createDirectory(at: newFolder, withIntermediateDirectories: true)
        let a = try h.makeRecording("20261205-100000-aaaa", uploadJSON: #"{"recording_id":"20261205-100000-aaaa"}"#)
        _ = try h.makeRecording("20261205-110000-bbbb")
        _ = try h.makeRecording("20261205-120000-cccc")
        try FileManager.default.createDirectory(at: h.recordings.appendingPathComponent("not-a-recording"), withIntermediateDirectories: true)
        h.boot()
        h.queue.busy = ["20261205-120000-cccc"]
        h.controller.toggleManually()   // идёт запись в старой папке
        let live = try XCTUnwrap(h.controller.session)
        h.settings.recordingsFolder = newFolder
        h.controller.settingsChanged()

        var report: RecordingMigration.Report?
        XCTAssertNil(h.controller.migrateRecordings(from: h.recordings) { report = $0 })
        XCTAssertEqual(h.controller.migrateRecordings(from: h.recordings) { _ in }, "Перенос уже идёт.")
        h.exec.drain()
        let r = try XCTUnwrap(report)
        XCTAssertEqual(r.moved, ["20261205-100000-aaaa", "20261205-110000-bbbb"])
        XCTAssertEqual(r.busy, ["20261205-120000-cccc"])
        XCTAssertEqual(r.active, [live.id])
        XCTAssertFalse(h.controller.isMigrating)

        let movedA = newFolder.appendingPathComponent(a.lastPathComponent)
        for f in ["capture.json", "mic.m4a", "system.m4a", "upload.json"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: movedA.appendingPathComponent(f).path), f)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        XCTAssertEqual(h.queue.directories["20261205-100000-aaaa"]?.path, movedA.path, "очередь знает новый путь")
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.directory.path), "идущая запись не тронута")
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.recordings.appendingPathComponent("not-a-recording").path))
        XCTAssertTrue(r.summary.hasPrefix("Перенесено записей: 2"), r.summary)

        // Перенесённая запись находится восстановлением/очередью по новому пути.
        XCTAssertEqual(RecordingStore.enqueueAllPending(recordings: newFolder, queue: FakeQueue()).sorted(),
                       ["20261205-100000-aaaa", "20261205-110000-bbbb"])
    }

    func testMigrationSkipsRecordingDuringProcessing() throws {
        let h = try Harness()
        let target = temp.appendingPathComponent("New", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let id = "20261205-140000-aaaa"
        let directory = try h.makeRecording(id)
        do {
            let lock = try RecordingProcessingLock(directory: directory)
            let report = RecordingMigration.run(from: h.recordings, to: target, exclude: [], queue: h.queue)
            XCTAssertEqual(report.busy, [id])
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
            withExtendedLifetime(lock) {}
        }
        XCTAssertEqual(RecordingMigration.run(from: h.recordings, to: target, exclude: [], queue: h.queue).moved, [id])
    }

    func testMigrationConflictAndFailureKeepSource() throws {
        let from = temp.appendingPathComponent("Old"), to = temp.appendingPathComponent("New")
        for id in ["20261205-100000-aaaa", "20261205-110000-bbbb"] {
            try FileManager.default.createDirectory(at: from.appendingPathComponent(id), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: to.appendingPathComponent("20261205-100000-aaaa"), withIntermediateDirectories: true)
        let q = FakeQueue()
        struct Fail: Error {}
        let r = RecordingMigration.run(from: from, to: to, exclude: [], queue: q, move: { _, _ in throw Fail() })
        XCTAssertEqual(r.conflicts, ["20261205-100000-aaaa"])
        XCTAssertEqual(r.failed, ["20261205-110000-bbbb"])
        XCTAssertTrue(r.moved.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: from.appendingPathComponent("20261205-110000-bbbb").path))
    }

    func testMoveDirectoryRenamesOnSameVolume() throws {
        let src = temp.appendingPathComponent("src"), dst = temp.appendingPathComponent("dst")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: src.appendingPathComponent("mic.m4a"))
        try RecordingMigration.moveDirectory(src, dst)
        XCTAssertFalse(FileManager.default.fileExists(atPath: src.path))
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("mic.m4a")), Data("x".utf8))
    }

    func testMigrationRefusedDuringRecovery() throws {
        let h = try Harness()
        h.controller.start()   // recovery ещё не закончен
        XCTAssertEqual(h.controller.migrateRecordings(from: h.recordings) { _ in },
                       "Подождите окончания восстановления записей.")
        h.exec.drain()
    }

    func testRecordingIdShape() {
        XCTAssertTrue(RecordingStore.isRecordingId("20261205-143012-ab12"))
        XCTAssertTrue(RecordingStore.isRecordingId("20260329-023000-ab12"), "время без разбора даты")
        XCTAssertFalse(RecordingStore.isRecordingId("not-a-recording"))
        XCTAssertFalse(RecordingStore.isRecordingId("20261205-143012"))
        XCTAssertFalse(RecordingStore.isRecordingId("20261205-143012-ab/12"))
    }

    func testPendingUploadCount() throws {
        let h = try Harness()
        _ = try h.makeRecording("20261205-100000-aaaa")
        _ = try h.makeRecording("20261205-110000-bbbb", uploadJSON: #"{"uploaded_at":"2026-12-05T12:00:00Z"}"#)
        _ = try h.makeRecording("20261205-120000-cccc", status: "recording")
        XCTAssertEqual(RecordingStore.pendingUploadCount(recordings: h.recordings), 1)
    }

    // MARK: Загруженный аудиофайл

    func testImportedRecordingGetsMetaAndGoesToUploadAndProcessing() throws {
        for upload in [true, false] {
            let h = try Harness()
            h.settings.s3Upload = upload
            h.boot()
            let id = "20261205-100000-aaaa"
            let dir = try h.makeRecording(id)
            try #"{"app":"import","app_name":"Загруженный файл","window_title":"Интервью"}"#
                .write(to: dir.appendingPathComponent("session.json"), atomically: true, encoding: .utf8)
            var ready: URL?
            h.controller.recordingImported(id: id) { ready = $0 }
            h.exec.drain()
            XCTAssertEqual(ready?.lastPathComponent, id)
            XCTAssertEqual(h.queue.directories.keys.sorted(), upload ? [id] : [])
            let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("meta.json"))) as? [String: Any])
            XCTAssertEqual(meta["app"] as? String, "import")
            XCTAssertEqual(meta["window_title"] as? String, "Интервью")
        }
    }

    func testUnfinishedOrMissingImportIsIgnored() throws {
        let h = try Harness()
        h.boot()
        _ = try h.makeRecording("20261205-100000-aaaa", status: "recording")
        for id in ["20261205-100000-aaaa", "20261205-100000-none"] {
            h.controller.recordingImported(id: id) { _ in XCTFail("не готово") }
        }
        h.exec.drain()
        XCTAssertTrue(h.queue.directories.isEmpty)
    }
}
