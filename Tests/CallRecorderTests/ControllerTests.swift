import XCTest
import CaptureKit
import DetectKit
import UploadKit
@testable import CallRecorder

// MARK: - Фейки

final class FakeCapture: CapturePort, @unchecked Sendable {
    var onError: ((Error) -> Void)?
    var failStart = false
    var startError: Error?
    var failStop = false
    var beforeStart: (() -> Void)?
    var beforeStop: (() -> Void)?
    private(set) var startedUptime: TimeInterval?
    private(set) var stoppedUptime: TimeInterval?
    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    let dir: URL
    init(dir: URL) { self.dir = dir }
    struct Boom: Error, LocalizedError { var errorDescription: String? { "boom" } }

    func start() throws {
        startCalls += 1
        if let startError { throw startError }
        if failStart { throw Boom() }
        beforeStart?(); startedUptime = ProcessInfo.processInfo.systemUptime
    }
    func stop() throws -> CaptureResult {
        stopCalls += 1
        stoppedUptime = ProcessInfo.processInfo.systemUptime; beforeStop?()
        if failStop { throw Boom() }
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        return CaptureResult(directory: dir, micURL: dir.appendingPathComponent("mic.m4a"),
                             systemURL: dir.appendingPathComponent("system.m4a"),
                             startedAt: t, endedAt: t.addingTimeInterval(60), durationSec: 60, sampleRate: 48_000)
    }
}

final class FakeSpeakerTracker: SpeakerTrackerPort {
    var stops = 0, waits = 0
    func stop() { stops += 1 }
    func waitUntilStopped() { waits += 1 }
}

@MainActor
final class FakeDetector: DetectorPort {
    var onStart: ((MicClient) -> Void)?
    var onStop: (() -> Void)?
    var isCallActive = false
    var isReady = true
    private(set) var starts = 0, stops = 0, resets = 0, suppresses = 0
    private(set) var updates: [DetectorConfig] = []
    func start() { starts += 1 }
    func stop() { stops += 1 }
    func update(config: DetectorConfig) { updates.append(config) }
    func suppressUntilMicReleased() { suppresses += 1 }
    func reset() { resets += 1; isCallActive = false }
}

final class FakeQueue: QueuePort, @unchecked Sendable {
    var onChange: (@Sendable ([UploadItemStatus]) -> Void)?
    private let lock = NSLock()
    private var _enqueued: [String] = []
    private(set) var configChanges = 0
    private(set) var started = false
    private(set) var suspends = 0
    private(set) var cleanupFolders: [URL] = []
    var directories: [String: URL] = [:]
    var busy = Set<String>()
    private(set) var held = Set<String>()
    private(set) var discarded: [String] = []
    var statusList: [UploadItemStatus] = []
    var enqueued: [String] { lock.lock(); defer { lock.unlock() }; return _enqueued }
    func enqueue(recordingDirectory: URL, recordingId: String) {
        lock.lock(); _enqueued.append(recordingId); directories[recordingId] = recordingDirectory; lock.unlock()
    }
    func start() { started = true }
    func retryNow() {}
    func cleanup(retentionDays: Int, recordings: URL) { cleanupFolders.append(recordings) }
    func configChanged() { configChanges += 1 }
    func statuses() -> [UploadItemStatus] { statusList }
    func suspend() { started = false; suspends += 1 }
    func hold(recordingId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if busy.contains(recordingId) { return false }
        held.insert(recordingId); return true
    }
    func relocate(recordingId: String, to directory: URL) {
        lock.lock(); held.remove(recordingId); directories[recordingId] = directory; lock.unlock()
    }
    func release(recordingId: String) { lock.lock(); held.remove(recordingId); lock.unlock() }
    func discard(recordingIds: [String]) { discarded += recordingIds }
}

/// Управляемые очереди: фон и main выполняются только по команде теста.
final class ManualExec: @unchecked Sendable {
    private var bg: [() -> Void] = []
    private var mn: [() -> Void] = []
    var executors: Executors {
        Executors(background: { [self] job in bg.append(job) }, main: { [self] job in mn.append(job) })
    }
    func runBackground() { let jobs = bg; bg = []; jobs.forEach { $0() } }
    func runMain() { let jobs = mn; mn = []; jobs.forEach { $0() } }
    func runOneBackground(at index: Int = 0) { bg.remove(at: index)() }
    /// Фон, затем main, пока есть работа.
    func drain() { while !bg.isEmpty || !mn.isEmpty { runBackground(); runMain() } }
}

@MainActor
final class Harness {
    let root: URL
    let detector = FakeDetector()
    let queue = FakeQueue()
    let exec = ManualExec()
    // По умолчанию выгрузка включена и настроена (как у существующего пользователя).
    var settings = SettingsSnapshot(autoRecord: false, detector: DetectorConfig(), retentionDays: 7,
                                    s3: S3Config(endpoint: URL(string: "https://s3.test")!, region: "r", bucket: "b"))
    var creds: S3Credentials? = S3Credentials(accessKeyId: "k", secretAccessKey: "s")
    var unfinishedList: [URL] = []
    var unfinishedCalls = 0
    var recovered: [URL] = []
    var captures: [FakeCapture] = []
    var failNextStart = false
    var nextStartError: Error?
    var permissions: [CapturePermission: PermissionState] = [:]
    var permissionRequests: [CapturePermission] = []
    var sounds = 0, holds = 0, releases = 0
    var micClients: [MicClient] = []
    var screenAllowed = false
    var screens: [FakeScreen] = []
    var screenAccessRequests = 0
    var savedRecordScreen: [Bool] = []
    var failSpeakerLaunch = false
    var speakerLaunches: [SpeakerLaunch] = []
    var speakerEvents: [SpeakerStartEvent] = []
    var trackers: [FakeSpeakerTracker] = []
    var controller: RecorderController!
    var clock = Date()
    var title: String? = "Weekly sync"
    var titleReads = 0

    var recordings: URL { root.appendingPathComponent("recordings") }

    init(diagnostics: FullAppDiagnostics? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cr-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        let deps = RecorderDeps(
            root: root,
            makeCapture: { [unowned self] dir in
                let c = FakeCapture(dir: dir)
                c.failStart = failNextStart
                c.startError = nextStartError
                failNextStart = false
                nextStartError = nil
                captures.append(c)
                return c
            },
            detector: detector, queue: queue,
            activeClients: { [unowned self] in micClients }, windowTitle: { [unowned self] _ in titleReads += 1; return title },
            settings: { [unowned self] in settings }, credentials: { [unowned self] in creds },
            unfinished: { [unowned self] _ in unfinishedCalls += 1; return unfinishedList },
            recover: { [unowned self] dir in
                recovered.append(dir)
                return CaptureResult(directory: dir, micURL: dir, systemURL: dir, startedAt: Date(), endedAt: Date(),
                                     durationSec: 1, sampleRate: 48_000)
            },
            exec: exec.executors,
            playSound: { [unowned self] in sounds += 1 },
            holdSleep: { [unowned self] in holds += 1 },
            releaseSleep: { [unowned self] in releases += 1 },
            screenCaptureGranted: { [unowned self] in screenAllowed },
            permissionState: { [unowned self] in permissions[$0] ?? .granted },
            requestPermission: { [unowned self] in permissionRequests.append($0) },
            makeScreen: { [unowned self] file in let screen = FakeScreen(file: file); screens.append(screen); return screen },
            saveRecordScreen: { [unowned self] in savedRecordScreen.append($0); settings.recordScreen = $0 },
            requestScreenAccess: { [unowned self] in screenAccessRequests += 1 },
            launchSpeaker: { [unowned self] launch in
                if failSpeakerLaunch { throw FakeCapture.Boom() }
                speakerLaunches.append(launch); let tracker = FakeSpeakerTracker(); trackers.append(tracker); return tracker
            }, speakerEvent: { [unowned self] in speakerEvents.append($0) }, now: { [unowned self] in clock })
        controller = RecorderController(deps: deps, diagnostics: diagnostics)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Запустить и дождаться конца recovery.
    func boot() {
        controller.start()
        exec.drain()
    }

    var client: MicClient { MicClient(pid: 123, processBundleID: "us.zoom.xos", appBundleID: "us.zoom.xos", appName: "zoom.us") }

    @discardableResult
    func makeRecording(_ id: String, status: String = "finalized", mic: Bool = true, system: Bool = true,
                       meta: Bool = false, uploadJSON: String? = nil) throws -> URL {
        let dir = recordings.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ended = status == "finalized" ? "\"2026-12-05T14:31:12+03:00\"" : "null"
        try """
        {"status":"\(status)","started_at":"2026-12-05T14:30:12+03:00","ended_at":\(ended),"sample_rate":48000,"frames":100}
        """.write(to: dir.appendingPathComponent("capture.json"), atomically: true, encoding: .utf8)
        if mic { try Data("a".utf8).write(to: dir.appendingPathComponent("mic.m4a")) }
        if system { try Data("a".utf8).write(to: dir.appendingPathComponent("system.m4a")) }
        if meta { try Data("{}".utf8).write(to: dir.appendingPathComponent("meta.json")) }
        if let u = uploadJSON { try u.write(to: dir.appendingPathComponent("upload.json"), atomically: true, encoding: .utf8) }
        return dir
    }
}

// MARK: - Тесты

@MainActor
final class ControllerTests: XCTestCase {

    // каталоги — источник правды для загрузки
    func testCR01_EnqueuesEveryFinalizedUnuploadedDirectory() throws {
        let h = try Harness()
        try h.makeRecording("20261205-100000-aaaa", meta: true)                       // meta есть, в очереди нет
        try h.makeRecording("20261205-100100-bbbb")                                    // meta нет — достроить
        try h.makeRecording("20261205-100200-cccc", meta: true,
                            uploadJSON: #"{"uploaded_at":"2026-12-05T15:00:00Z"}"#)    // уже загружена
        try h.makeRecording("20261205-100300-dddd", mic: true, system: false)          // нет второй дорожки
        try h.makeRecording("20261205-100400-eeee", status: "recording")               // не финализирована
        try h.makeRecording("20261205-100500-ffff", meta: true, uploadJSON: #"{"uploaded_at":null}"#)
        h.boot()
        XCTAssertEqual(h.queue.enqueued.sorted(),
                       ["20261205-100000-aaaa", "20261205-100100-bbbb", "20261205-100500-ffff"])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: h.recordings.appendingPathComponent("20261205-100100-bbbb/meta.json").path))
    }

    // запись запрещена до конца recovery, recovery — только по снятому списку
    func testCR07_RecoverySnapshotAndStartBlocked() throws {
        let h = try Harness()
        h.settings.autoRecord = true
        let crashed = try h.makeRecording("20261205-090000-aaaa", status: "recording")
        h.unfinishedList = [crashed]
        h.controller.start()
        XCTAssertEqual(h.controller.phase, .recovering)
        XCTAssertEqual(h.detector.starts, 0, "детектор стартует после recovery")
        h.controller.startManually()
        XCTAssertEqual(h.controller.phase, .recovering)
        XCTAssertTrue(h.captures.isEmpty, "ручной старт до конца recovery запрещён")
        // «живой» каталог, появившийся после снятия списка, не трогаем
        let live = try h.makeRecording("20261205-090100-bbbb", status: "recording")
        h.exec.runBackground()
        XCTAssertEqual(h.recovered, [crashed])
        XCTAssertFalse(h.recovered.contains(live))
        h.exec.runMain()
        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertEqual(h.detector.starts, 1)
    }

    // отказ старта: ошибка в меню, reset детектора, без сессии и мусора на диске
    func testStartFailure() throws {
        let h = try Harness()
        h.boot()
        h.failNextStart = true
        h.controller.startManually()
        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertNil(h.controller.session)
        XCTAssertNotNil(h.controller.lastError)
        XCTAssertEqual(h.detector.resets, 1)
        XCTAssertEqual(h.holds, 0)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: h.recordings.path))?.count, 0)
    }

    func testDoubleStartIgnored() throws {
        let h = try Harness()
        h.boot()
        h.controller.startManually()
        h.controller.startManually()
        XCTAssertEqual(h.captures.count, 1)
        XCTAssertEqual(h.captures[0].startCalls, 1)
        XCTAssertEqual(h.holds, 1)
        XCTAssertEqual(h.sounds, 1)
    }

    // любая ручная остановка подавляет автостарт, даже если детектор ещё не «active»
    func testCR06_ManualStopAlwaysSuppresses() throws {
        let h = try Harness()
        h.settings.autoRecord = true
        h.boot()
        h.detector.isCallActive = false
        h.controller.startManually()
        h.controller.stopManually()
        XCTAssertEqual(h.detector.suppresses, 1)
        h.exec.drain()
    }

    // выключение автозаписи во время автосессии — автостоп сохраняется, новые автостарты запрещены
    func testCR05_DisableAutoRecordDuringAutoSession() throws {
        let h = try Harness()
        h.settings.autoRecord = true
        h.boot()
        h.detector.onStart?(h.client)
        XCTAssertEqual(h.controller.phase, .recording)
        XCTAssertEqual(h.controller.session?.manual, false)

        h.settings.autoRecord = false
        h.controller.settingsChanged()
        XCTAssertEqual(h.detector.stops, 0, "детектор должен дожить до штатного автостопа")
        XCTAssertEqual(h.controller.phase, .recording)

        h.detector.onStop?()
        XCTAssertEqual(h.controller.phase, .saving)
        h.exec.drain()
        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertEqual(h.detector.stops, 1, "после автосессии детектор останавливается")
        XCTAssertEqual(h.queue.enqueued.count, 1)

        // новый автостарт при выключенной автозаписи — отказ + reset
        let resets = h.detector.resets
        h.detector.onStart?(h.client)
        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertEqual(h.detector.resets, resets + 1)
        XCTAssertEqual(h.captures.count, 1)
    }

    func testCR05_ManualSessionUnaffectedByAutoRecordToggle() throws {
        let h = try Harness()
        h.settings.autoRecord = true
        h.boot()
        h.controller.startManually()
        h.settings.autoRecord = false
        h.controller.settingsChanged()
        XCTAssertEqual(h.controller.phase, .recording)
        // автостоп детектора ручную сессию не завершает
        h.detector.onStop?()
        XCTAssertEqual(h.controller.phase, .recording)
    }

    // сон, пробуждение, ошибка capture
    func testCR04_SleepWakeAndErrorsResetDetector() throws {
        let h = try Harness()
        h.settings.autoRecord = true
        h.boot()
        h.detector.onStart?(h.client)
        let r0 = h.detector.resets
        h.controller.willSleep()
        XCTAssertEqual(h.controller.phase, .saving)
        XCTAssertEqual(h.detector.resets, r0 + 1)
        h.exec.drain()
        h.controller.didWake()
        XCTAssertEqual(h.detector.resets, r0 + 2)
        XCTAssertEqual(h.queue.enqueued.count, 1)

        // ошибка capture во время записи
        h.detector.onStart?(h.client)
        let r1 = h.detector.resets
        h.captures.last?.onError?(FakeCapture.Boom())
        XCTAssertEqual(h.controller.phase, .saving)
        XCTAssertEqual(h.detector.resets, r1 + 1)
        XCTAssertTrue(h.controller.lastError?.contains("boom") ?? false)
        h.exec.drain()
        XCTAssertEqual(h.queue.enqueued.count, 2)
    }

    // stop вне main, «Сохранение…» блокирует старт и повторную остановку
    func testSavingStateBlocksStartAndStop() throws {
        let h = try Harness()
        h.boot()
        h.controller.startManually()
        let dir = h.controller.session!.directory
        h.controller.stopManually()
        XCTAssertEqual(h.controller.phase, .saving)
        XCTAssertEqual(h.captures[0].stopCalls, 0, "stop() выполняется в фоне, не синхронно на main")
        h.controller.startManually()
        XCTAssertEqual(h.captures.count, 1, "во время сохранения старт запрещён")
        h.controller.stopManually()
        h.exec.runBackground()
        XCTAssertEqual(h.captures[0].stopCalls, 1)
        XCTAssertEqual(h.controller.phase, .saving, "возврат на main ещё не выполнен")
        h.exec.runMain()
        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertEqual(h.queue.enqueued.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("meta.json").path))
        XCTAssertEqual(h.releases, 1)
        h.controller.startManually()
        XCTAssertEqual(h.captures.count, 2)
    }

    func testStopFailureReportsError() throws {
        let h = try Harness()
        h.boot()
        h.controller.startManually()
        h.captures[0].failStop = true
        h.controller.stopManually()
        h.exec.drain()
        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertNotNil(h.controller.lastError)
        XCTAssertTrue(h.queue.enqueued.isEmpty)
    }

    // выход во время записи: ждём финализацию
    func testTerminateWaitsForFinalization() throws {
        let h = try Harness()
        h.boot()
        h.controller.startManually()
        var done = false
        XCTAssertTrue(h.controller.prepareToTerminate { done = true })
        XCTAssertFalse(done)
        h.exec.drain()
        XCTAssertTrue(done)
        XCTAssertEqual(h.queue.enqueued.count, 1)
        XCTAssertFalse(h.controller.prepareToTerminate { })
    }

    // снимок настроек применяется к детектору и очереди
    func testCR03_SettingsSnapshotApplied() throws {
        let h = try Harness()
        h.boot()
        var cfg = h.settings.detector
        cfg.startDelay = 5; cfg.exclusions = ["us.zoom"]
        h.settings.detector = cfg
        h.controller.settingsChanged()
        XCTAssertEqual(h.detector.updates, [cfg])
        XCTAssertEqual(h.queue.configChanges, 0)

        h.settings.s3 = S3Config(endpoint: URL(string: "https://s3.example.com")!, region: "r", bucket: "b")
        h.controller.settingsChanged()
        XCTAssertEqual(h.queue.configChanges, 1)
        h.controller.settingsChanged()
        XCTAssertEqual(h.queue.configChanges, 1, "без изменений очередь не будим")

        h.creds = S3Credentials(accessKeyId: "k2", secretAccessKey: "s")
        h.controller.settingsChanged()
        XCTAssertEqual(h.queue.configChanges, 2)
    }

    // автозапись включают в меню: детектор запускается
    func testEnablingAutoRecordStartsDetector() throws {
        let h = try Harness()
        h.boot()
        XCTAssertEqual(h.detector.starts, 0)
        h.settings.autoRecord = true
        h.controller.settingsChanged()
        XCTAssertEqual(h.detector.starts, 1)
    }

    func testRecordingIdFormat() {
        let id = RecorderController.makeRecordingId()
        XCTAssertNotNil(id.range(of: #"^\d{8}-\d{6}-[a-z0-9]{4}$"#, options: .regularExpression))
    }

    func testMetaMatchesSpec() throws {
        let h = try Harness()
        h.boot()
        h.controller.startManually()
        let dir = h.controller.session!.directory
        h.controller.stopManually()
        h.exec.drain()
        let obj = try JSONSerialization.jsonObject(
            with: Data(contentsOf: dir.appendingPathComponent("meta.json"))) as! [String: Any]
        XCTAssertEqual(obj["schema"] as? Int, 1)
        XCTAssertEqual(obj["recording_id"] as? String, dir.lastPathComponent)
        XCTAssertEqual(obj["app"] as? String, "manual")
        XCTAssertEqual(obj["app_name"] as? String, "Вручную")
        XCTAssertEqual(obj["duration_sec"] as? Int, 60)
        XCTAssertEqual((obj["tracks"] as? [String: Any])?.count, 2)
        XCTAssertNotNil(obj["window_title"])   // null присутствует как ключ
    }
}
