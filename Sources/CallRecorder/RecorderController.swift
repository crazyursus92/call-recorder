import AppKit
import IOKit.pwr_mgt
import os
import CaptureKit
import DetectKit
import UploadKit
import SpeakerCore

/// Всё, что контроллеру нужно снаружи (в тестах подменяется).
@MainActor
struct RecorderDeps {
    var root: URL
    var makeCapture: (URL) -> CapturePort
    var detector: DetectorPort
    var queue: QueuePort
    var activeClients: () -> [MicClient]
    var windowTitle: (pid_t) -> String?
    var settings: () -> SettingsSnapshot
    var credentials: () -> S3Credentials?
    var unfinished: (URL) -> [URL]
    var recover: (URL) throws -> CaptureResult
    var exec: Executors
    var playSound: () -> Void
    var holdSleep: () -> Void
    var releaseSleep: () -> Void
    var screenCaptureGranted: () -> Bool = { SpeakerPermission.granted }
    var permissionState: (CapturePermission) -> PermissionState = { AudioPermissions.state($0) }
    var requestPermission: (CapturePermission) -> Void = { p in Task { _ = await AudioPermissions.request(p) } }
    /// Аргумент — файл видео в папке записи (`ScreenRecordingPlan.file(in:)`).
    var makeScreen: (URL) -> ScreenRecordingPort? = { file in
        if #available(macOS 14.2, *) { return ScreenRecorder(file: file) } else { return nil }
    }
    /// Переключатель на плашке меняет ту же настройку, что «Настройки → Запись → Записывать экран».
    var saveRecordScreen: (Bool) -> Void = { AppSettings.defaults.set($0, forKey: Keys.recordScreen) }
    var requestScreenAccess: () -> Void = { _ = CGRequestScreenCaptureAccess() }
    var launchSpeaker: (SpeakerLaunch) throws -> SpeakerTrackerPort = { try SpeakerTrackerProcess($0) }
    var speakerEvent: (SpeakerStartEvent) -> Void = SpeakerStartEvent.log
    var now: () -> Date = Date.init
}

/// Оркестрация: детектор → запись → meta.json → очередь загрузки.
@MainActor
final class RecorderController {
    enum Phase: Equatable { case recovering, idle, recording, saving }

    struct ActiveSession {
        let id: String
        let directory: URL
        let startedAt: Date
        let appName: String
        /// Bundle ID приложения-источника (nil — ручная запись): иконка на плашке.
        let appBundleID: String?
        /// Заголовок окна источника (Accessibility), если был доступен.
        var windowTitle: String? = nil
        let manual: Bool
        let capture: CapturePort
        var source: MicClient? = nil
        var split: RecordingSplit? = nil
        /// Запись экрана, если включена в настройках и macOS её разрешила.
        var screen: ScreenRecordingPort? = nil
        var info: SessionInfo { SessionInfo(app: appBundleID ?? "manual", appName: appName, windowTitle: windowTitle, split: split) }
    }

    private let deps: RecorderDeps
    private let diagnostics: FullAppDiagnostics?
    private(set) var phase: Phase = .recovering
    private(set) var session: ActiveSession?
    private(set) var lastError: String?
    /// Запуск записи упёрся в это разрешение. Сбрасывается удачным стартом.
    private(set) var missingPermission: CapturePermission?
    /// Разрешение уже выдано, но macOS применит его только к новому процессу: нужен перезапуск.
    var permissionNeedsRestart: Bool { missingPermission.map { deps.permissionState($0) == .granted } ?? false }
    /// Папка записей недоступна (отключённый диск и т.п.): запись не начинается, путь молча не подменяется.
    private(set) var storageError: String?
    /// Ошибка для меню, окна управления и публичного статуса.
    var displayError: String? { storageError ?? lastError }
    /// Выгрузка в S3 включена и настроена (эндпойнт, бакет, ключи). Иначе очередь не работает.
    private(set) var uploadsActive = false
    /// Идёт перенос записей из прежней папки.
    private(set) var isMigrating = false
    private(set) var lastMigration: RecordingMigration.Report?

    private var detector: DetectorPort { deps.detector }
    private var queue: QueuePort { deps.queue }
    private var applied: SettingsSnapshot
    private var appliedCreds: S3Credentials?
    private var readyChecks = 0
    private var terminateCompletion: (() -> Void)?
    private var cleanupTimer: Timer?
    private var speakerTracker: SpeakerTrackerPort?
    private(set) var pendingSaves = Set<String>()
    private(set) var lastSavedRecording: SavedRecording?
    private var titleTimer: Timer?
    private var titleState = MeetingTitleState(title: nil)
    var isMonitoringTitles: Bool { titleTimer != nil }
    private let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "recorder")

    // Статусы загрузки приходят не с main: кладём под замок, меню прочитает при открытии.
    private let uploadLock = NSLock()
    private nonisolated(unsafe) var uploadStatuses: [UploadItemStatus] = []

    var root: URL { deps.root }
    var recordingsRoot: URL { applied.recordingsFolder ?? deps.root.appendingPathComponent("recordings", isDirectory: true) }
    var isRecording: Bool { phase == .recording }
    var canStartManually: Bool { phase == .idle }
    var screenCaptureGranted: Bool { deps.screenCaptureGranted() }
    /// Публичный статус: идёт ли трекинг говорящих в текущей записи.
    var isSpeakerTracking: Bool { speakerTracker != nil }

    deinit { titleTimer?.invalidate(); cleanupTimer?.invalidate() }

    init(deps: RecorderDeps, diagnostics: FullAppDiagnostics? = nil) {
        self.deps = deps
        self.diagnostics = diagnostics
        applied = deps.settings()
        appliedCreds = deps.credentials()
        uploadsActive = Self.uploadsActive(applied, appliedCreds)
        deps.detector.onStart = { [weak self] client in
            MainActor.assumeIsolated { self?.detectorStarted(client) }
        }
        deps.detector.onStop = { [weak self] in
            MainActor.assumeIsolated { self?.detectorStopped() }
        }
        deps.queue.onChange = { [weak self] items in
            guard let self else { return }
            self.uploadLock.lock(); self.uploadStatuses = items; self.uploadLock.unlock()
            // Библиотека показывает очередь: сообщаем на main (сам пост дешёвый, без подписчиков — пустой).
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .recordingStateChanged, object: nil)
            }
        }
    }

    /// Боевая конфигурация.
    static func live(diagnostics: FullAppDiagnostics? = nil) -> (RecorderController, ConfigProvider?) {
        let root = AppSettings.dataRoot
        // Создаём только папку по умолчанию; выбранную пользователем — нет (см. storageError).
        try? FileManager.default.createDirectory(at: AppSettings.defaultRecordingsFolder,
                                                 withIntermediateDirectories: true)
        let noConfig = diagnostics?.options.disabled.contains(.configProvider) == true
        let provider = noConfig ? nil : ConfigProvider()
        let settings: () -> SettingsSnapshot = noConfig
            ? { SettingsSnapshot(autoRecord: true, detector: DetectorConfig(), retentionDays: 7, s3: nil) }
            : { SettingsSnapshot.read() }
        let detector: DetectorPort = diagnostics?.options.disabled.contains(.detector) == true
            ? DisabledDiagnosticDetector() : CallDetector(config: noConfig ? DetectorConfig() : AppSettings.detectorConfig())
        let queue: QueuePort = diagnostics?.options.disabled.contains(.queue) == true
            ? DisabledDiagnosticQueue()
            : UploadQueue(root: root, config: { AppSettings.s3UploadEnabled() ? provider?.current() : nil })
        diagnostics?.note("live: ConfigProvider=\(provider != nil), SettingsSnapshot.read=\(!noConfig), UploadQueue=\(queue is UploadQueue), detector=\(detector is CallDetector)")
        var assertion: IOPMAssertionID = 0
        let deps = RecorderDeps(
            root: root,
            makeCapture: { directory in
                let capture = CallCapture(directory: directory)
                diagnostics?.captureCreated(capture, directory: directory)
                return capture
            },
            detector: detector, queue: queue,
            activeClients: { diagnostics?.options.disabled.contains(.detector) == true ? [] : MicUsage.activeClients() },
            windowTitle: { WindowInfo.title(pid: $0) },
            settings: settings,
            credentials: { provider?.invalidate(); return provider?.currentCredentials() },
            unfinished: { CaptureRecovery.unfinished(in: $0) },
            recover: { try CaptureRecovery.recover(directory: $0) },
            exec: .live,
            playSound: {
                guard diagnostics?.options.disabled.contains(.sound) != true else { diagnostics?.note("NSSound отключён"); return }
                diagnostics?.note("NSSound(Tink).play begin")
                let result = NSSound(named: "Tink")?.play() ?? false
                diagnostics?.note("NSSound(Tink).play returned=\(result)")
            },
            holdSleep: {
                guard diagnostics?.options.disabled.contains(.sleepAssertion) != true else { diagnostics?.note("IOPM assertion отключён"); return }
                guard assertion == 0 else { return }
                diagnostics?.note("IOPMAssertionCreate begin")
                let status = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                            IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                            "Запись звонка" as CFString, &assertion)
                diagnostics?.note("IOPMAssertionCreate status=\(status), id=\(assertion)")
            },
            releaseSleep: { if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 } })
        return (RecorderController(deps: deps, diagnostics: diagnostics), provider)
    }

    // MARK: - Запуск и восстановление

    /// Диагностический обход start(): только разрешение ручного старта, без запуска служб.
    func allowManualRecordingForDiagnostics() {
        guard diagnostics?.options.disabled.contains(.controllerStart) == true, phase == .recovering else { return }
        phase = .idle
        diagnostics?.note("RecorderController.start отключён; ручная запись разрешена без recovery/queue.start/cleanupTimer")
    }

    /// список кандидатов снимается сразу, до старта детектора и до разрешения записи;
    /// recovery идёт в фоне только над этим списком, затем записи разрешаются.
    func start() {
        phase = .recovering
        applied = deps.settings()
        appliedCreds = deps.credentials()
        uploadsActive = Self.uploadsActive(applied, appliedCreds)
        checkStorage()
        cleanupSpeakerDebug()
        if diagnostics?.options.disabled.contains(.recovery) == true {
            diagnostics?.note("Recovery и enqueueAllPending отключены")
            if uploadsActive { queue.start() }
            recoveryFinished()
            return
        }
        let candidates = deps.unfinished(recordingsRoot)
        diagnostics?.note("Recovery begin: candidates=\(candidates.count)")
        // Выгрузка выключена или не настроена: очередь не запускается и не ретраит.
        let upload = uploadsActive
        if upload { queue.start() }
        let recordings = recordingsRoot
        let recover = deps.recover
        let queue = self.queue
        let retention = applied.retentionDays
        let since = applied.s3UploadSince
        deps.exec.background { [weak self] in
            RecordingStore.recover(candidates: candidates, recover: recover)
            // Неудачные восстановления без аудио — мусор; с аудио — ждут ручного разбора (до retentionDays).
            RecordingStore.cleanQuarantine(recordings: recordings, retentionDays: retention)
            if upload { RecordingStore.enqueueAllPending(recordings: recordings, queue: queue, since: since) }
            self?.deps.exec.main {
                MainActor.assumeIsolated { self?.recoveryFinished() }
            }
        }
    }

    private func recoveryFinished() {
        diagnostics?.note("recoveryFinished")
        phase = .idle
        post()
        syncDetector()
        queue.cleanup(retentionDays: deps.settings().retentionDays, recordings: recordingsRoot)
        scheduleDailyCleanup()
    }

    private func scheduleDailyCleanup() {
        guard cleanupTimer == nil else { return }
        // Раз в сутки; большой tolerance, чтобы система не будила процесс ради таймера.
        let t = Timer(timeInterval: 86_400, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let days = self.deps.settings().retentionDays
                self.queue.cleanup(retentionDays: days, recordings: self.recordingsRoot)
                let recordings = self.recordingsRoot
                self.deps.exec.background { RecordingStore.cleanQuarantine(recordings: recordings, retentionDays: days) }
                self.cleanupSpeakerDebug()
            }
        }
        t.tolerance = 3_600
        RunLoop.main.add(t, forMode: .common)
        cleanupTimer = t
    }

    private func cleanupSpeakerDebug() {
        let root = SpeakerDebugFiles.root(dataRoot: deps.root), hours = deps.settings().speakerDebugRetentionHours
        deps.exec.background {
            let logger = Logger(subsystem: "org.aozhiganov.callrecorder", category: "speakers")
            do {
                let count = try SpeakerDebugFiles.cleanup(root: root, retentionHours: hours)
                logger.notice("speaker-debug cleanup removed=\(count, privacy: .public)")
            } catch { logger.error("speaker-debug cleanup failed: \(error.localizedDescription, privacy: .private)") }
        }
    }

    // MARK: - Настройки

    /// Согласованный снимок применяется целиком: детектор, автозапись, очередь загрузки.
    func settingsChanged() {
        let snap = deps.settings()
        let creds = deps.credentials()
        let s3Changed = snap.s3 != applied.s3 || creds != appliedCreds
        let detectorChanged = snap.detector != applied.detector
        let folderChanged = snap.recordingsFolder != applied.recordingsFolder
        applied = snap
        appliedCreds = creds
        updateTitleMonitoring()
        if !snap.speakerDetection { speakerTracker?.stop() }
        if detectorChanged { detector.update(config: snap.detector) }
        syncDetector()
        checkStorage()
        if folderChanged { log.notice("recordings folder changed") }
        let wasActive = uploadsActive
        uploadsActive = Self.uploadsActive(snap, creds)
        if wasActive, !uploadsActive {
            queue.suspend()
        } else if !wasActive, uploadsActive {
            resumeUploads()
        } else if uploadsActive, s3Changed {
            queue.configChanged()
        }
        post()   // автозапись могла смениться — обновить Библиотеку
    }

    nonisolated static func uploadsActive(_ s: SettingsSnapshot, _ creds: S3Credentials?) -> Bool {
        s.s3Upload && s.s3 != nil && creds != nil
    }

    /// Выгрузку включили (или дозаполнили ключи): очередь стартует, невыгруженные записи встают в неё.
    /// Если пользователь отказался от прошлых записей, они убираются и из сохранённой очереди.
    private func resumeUploads() {
        let since = applied.s3UploadSince
        if let since {
            let old = queue.statuses().filter { $0.state != .done }.map(\.recordingId)
                .filter { (RecordingStore.recordingDate(id: $0) ?? .distantPast) < since }
            queue.discard(recordingIds: old)
        }
        queue.start()
        queue.configChanged()
        guard phase != .recovering else { return }   // recovery сам поставит записи в очередь
        let recordings = recordingsRoot, queue = self.queue
        deps.exec.background { RecordingStore.enqueueAllPending(recordings: recordings, queue: queue, since: since) }
    }


    /// Папка записей доступна? Ошибка видна в меню и статусе, пока папку не вернут или не сменят.
    @discardableResult
    func checkStorage() -> Bool {
        let problem = AppSettings.recordingsFolderProblem(recordingsRoot, isCustom: applied.recordingsFolder != nil)
        if problem != storageError {
            storageError = problem
            if let problem { log.error("storage: \(problem, privacy: .private)") }
            post()
        }
        return problem == nil
    }

    // MARK: - Перенос записей

    /// Перенос каталогов из прежней папки в текущую. Идущая запись и сохраняемые записи пропускаются.
    /// Возвращает текст отказа или nil, если перенос запущен; `done` вызывается на main с отчётом.
    @discardableResult
    func migrateRecordings(from old: URL, done: @escaping (RecordingMigration.Report) -> Void) -> String? {
        if isMigrating { return "Перенос уже идёт." }
        if phase == .recovering { return "Подождите окончания восстановления записей." }
        guard checkStorage() else { return storageError }
        let target = recordingsRoot
        guard old.standardizedFileURL.path != target.standardizedFileURL.path else { return "Папки совпадают." }
        var exclude = pendingSaves
        if let id = session?.id { exclude.insert(id) }
        isMigrating = true
        post()
        let queue = self.queue
        deps.exec.background { [weak self] in
            let report = RecordingMigration.run(from: old, to: target, exclude: exclude, queue: queue)
            self?.deps.exec.main {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isMigrating = false
                    self.lastMigration = report
                    self.post()
                    done(report)
                }
            }
        }
        return nil
    }

    func setAutoRecord(_ on: Bool) {
        AppSettings.autoRecord = on
        settingsChanged()
    }

    /// Детектор нужен при включённой автозаписи, а также пока идёт автоматическая сессия:
    /// выключение автозаписи запрещает только новые автостарты.
    private func syncDetector() {
        guard diagnostics?.options.disabled.contains(.controllerStart) != true else { return }
        guard phase != .recovering else { return }   // стартует после recovery
        let autoSessionActive = session.map { !$0.manual } ?? false
        if applied.autoRecord || autoSessionActive { startDetectorWhenReady() } else { detector.stop() }
    }

    private func startDetectorWhenReady() {
        if detector.isReady || readyChecks >= 40 {
            readyChecks = 0
            detector.start()
            return
        }
        readyChecks += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let autoSessionActive = self.session.map { !$0.manual } ?? false
                if self.phase != .recovering, self.applied.autoRecord || autoSessionActive {
                    self.startDetectorWhenReady()
                } else { self.readyChecks = 0 }
            }
        }
    }

    // MARK: - Детектор

    private func detectorStarted(_ client: MicClient) {
        if let diagnostics {
            diagnostics.note("Detector.onStart: тест ожидает запланированный ручной toggle")
            return
        }
        if phase == .recording { return }   // ручная запись уже идёт
        guard applied.autoRecord, phase == .idle else {
            detector.reset()                // не записали — отсчёт startDelay начнётся заново
            return
        }
        beginRecording(manual: false, source: client)
    }

    private func detectorStopped() {
        guard let s = session, !s.manual else { return }
        finishRecording()
    }

    // MARK: - Запись

    func startManually() {
        guard phase == .idle else { return }
        let clients = deps.activeClients()
        let source = clients.first(where: { applied.detector.allows($0) }) ?? clients.first
        beginRecording(manual: true, source: source)
    }

    /// Кнопка меню, окна управления и ⌃⌥⌘R.
    func toggleManually() {
        if isRecording { stopManually() } else { startManually() }
    }

    /// Ручной стоп подавляет текущих клиентов; новый звонящий не блокируется ими.
    func stopManually() {
        guard phase == .recording else { return }
        detector.suppressUntilMicReleased()
        finishRecording()
    }

    private func beginRecording(manual: Bool, source: MicClient?) {
        // Недоступная папка: не начинаем и не создаём её заново (отключённый диск ≠ пустая папка).
        guard checkStorage() else {
            log.error("start refused: recordings folder unavailable")
            detector.reset()
            post(); return
        }
        let rawTitle = source.flatMap { deps.windowTitle($0.pid) }
        do {
            session = try createSession(manual: manual, source: source, title: manual ? rawTitle : MeetingTitle.normalize(rawTitle))
        } catch CaptureError.missing(let permission) {
            missingPermission = permission
            lastError = "Запись не началась: нужно разрешение «\(permission.title)»."
            log.error("start refused: permission \(permission.rawValue, privacy: .public) state=\(self.deps.permissionState(permission).rawValue, privacy: .public)")
            // Решения ещё не было: пусть macOS сама спросит, иначе приложения нет даже в списке настроек.
            if deps.permissionState(permission) == .notDetermined { deps.requestPermission(permission) }
            detector.reset()
            post(); return
        } catch {
            lastError = "Не удалось начать запись: \(error.localizedDescription). Проверьте «Настройки… → Права»."
            log.error("start failed: \(error.localizedDescription, privacy: .public)")
            detector.reset()
            post(); return
        }
        lastError = screenIssue
        missingPermission = nil
        phase = .recording
        titleState = MeetingTitleState(title: session?.windowTitle)
        updateTitleMonitoring()
        if !manual, let session { startSpeakerTracker(source: source, directory: session.directory) }
        deps.holdSleep()
        deps.playSound()
        post()
    }

    private func createSession(manual: Bool, source: MicClient?, title: String?, split: RecordingSplit? = nil) throws -> ActiveSession {
        if applied.recordingsFolder != nil, !checkStorage() { throw StorageUnavailable(message: storageError ?? "") }
        var id = Self.makeRecordingId(now: deps.now())
        while FileManager.default.fileExists(atPath: recordingsRoot.appendingPathComponent(id).path) { id = Self.makeRecordingId(now: deps.now()) }
        let dir = recordingsRoot.appendingPathComponent(id, isDirectory: true)
        let appBundle = source?.appBundleID ?? "manual"
        let appName = source?.appName ?? "Вручную"
        let capture = deps.makeCapture(dir)
        capture.onError = { [weak self] error in
            MainActor.assumeIsolated { self?.captureFailed(error, recordingID: id) }
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONFile.write(SessionInfo(app: appBundle, appName: appName, windowTitle: title, split: split),
                               to: dir.appendingPathComponent("session.json"))
            try capture.start()
            diagnostics?.note("capture.start вернулся; далее holdSleep и playSound")
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        return ActiveSession(id: id, directory: dir, startedAt: deps.now(), appName: appName,
            appBundleID: source?.appBundleID, windowTitle: title, manual: manual, capture: capture, source: source, split: split,
            screen: startScreen(in: dir, recordingID: id))
    }

    /// Почему экран не пишется в текущей записи (звук при этом пишется).
    private(set) var screenIssue: String?
    static let screenPermissionText = "Экран не записывается: разрешите CallRecorder «Запись экрана» в Системных настройках → Конфиденциальность и безопасность и перезапустите приложение. Звук записывается."

    private func startScreen(in dir: URL, recordingID: String) -> ScreenRecordingPort? {
        screenIssue = nil
        guard applied.recordScreen else { return nil }
        guard deps.screenCaptureGranted() else {
            screenIssue = Self.screenPermissionText
            log.error("screen recording skipped: no permission")
            deps.requestScreenAccess()
            return nil
        }
        guard let screen = deps.makeScreen(ScreenRecordingPlan.file(in: dir)) else { return nil }
        let exec = deps.exec
        screen.onFailure = { [weak self] message in
            exec.main {
                MainActor.assumeIsolated {
                    guard let self, self.session?.id == recordingID else { return }
                    self.screenIssue = message + " Звук записывается."
                    self.lastError = self.screenIssue
                    self.post()
                }
            }
        }
        screen.start()
        return screen
    }

    /// Настройка «Записывать экран» (её показывает переключатель на плашке).
    var recordsScreen: Bool { applied.recordScreen }

    /// Переключатель на плашке: сохраняет настройку и сразу включает или выключает экран в текущей записи.
    /// Звук не прерывается. Повторное включение в той же записи пишет следующий файл (`screen-2.mov`…).
    func setRecordScreen(_ on: Bool) {
        deps.saveRecordScreen(on)
        applied.recordScreen = on
        if phase == .recording, var s = session {
            if on, s.screen == nil {
                s.screen = startScreen(in: s.directory, recordingID: s.id)
                session = s
                lastError = screenIssue
            } else if !on, let screen = s.screen {
                s.screen = nil
                session = s
                let hadIssue = screenIssue != nil && lastError == screenIssue
                screenIssue = nil
                if hadIssue { lastError = nil }
                deps.exec.background { screen.stopAndWait(timeout: 10) }
            } else if !on, screenIssue != nil {
                if lastError == screenIssue { lastError = nil }
                screenIssue = nil
            }
        }
        log.notice("record screen toggled: \(on, privacy: .public)")
        post()
    }

    func splitManually() {
        switch phase {
        case .recording: rotateRecording(reason: .manual)
        case .idle: startManually()
        case .saving, .recovering: log.notice("split ignored: controller busy")
        }
    }

    @discardableResult
    func rotateRecording(reason: RecordingSplit.Reason, title: String? = nil) -> Bool {
        guard var old = session, phase == .recording, terminateCompletion == nil else { return false }
        let next: ActiveSession
        do {
            // stop() включает ремукс. Запускаем новый захват до stop старого, без паузы на сохранение.
            next = try createSession(manual: old.manual, source: old.source, title: title ?? old.windowTitle,
                                     split: RecordingSplit(reason: reason, previousID: old.id))
        } catch {
            lastError = "Не удалось разделить запись: \(error.localizedDescription). Текущая запись продолжается."
            post(); return false
        }
        old.split = RecordingSplit(reason: reason, previousID: old.split?.previousID, nextID: next.id)
        lastError = screenIssue
        do { try JSONFile.write(old.info, to: old.directory.appendingPathComponent("session.json")) }
        catch { lastError = "Не удалось записать связь частей: \(error.localizedDescription)" } // повторим при сохранении
        let tracker = speakerTracker
        speakerTracker = nil; tracker?.stop()
        session = next
        titleState = MeetingTitleState(title: next.windowTitle)
        save(old, tracker: tracker)
        if !next.manual { startSpeakerTracker(source: next.source, directory: next.directory) }
        updateTitleMonitoring()
        log.notice("split reason=\(reason.rawValue, privacy: .public) from=\(old.id, privacy: .public) to=\(next.id, privacy: .public)")
        post()
        return true
    }

    private func updateTitleMonitoring() {
        guard phase == .recording, let session, !session.manual, session.source != nil, applied.splitOnTitleChange else {
            titleTimer?.invalidate(); titleTimer = nil
            titleState = MeetingTitleState(title: session?.windowTitle)
            return
        }
        guard titleTimer == nil else { return }
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkMeetingTitle() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common); titleTimer = timer
    }

    func checkMeetingTitle() {
        guard phase == .recording, var current = session, !current.manual, applied.splitOnTitleChange,
              let source = current.source else { return }
        let now = deps.now()
        switch titleState.observe(deps.windowTitle(source.pid), at: now, recordingAge: now.timeIntervalSince(current.startedAt)) {
        case .none: break
        case .refine(let title):
            current.windowTitle = title; session = current
            do { try JSONFile.write(current.info, to: current.directory.appendingPathComponent("session.json")) }
            catch { lastError = "Не удалось уточнить название встречи: \(error.localizedDescription)" }
            post()
        case .rotate(let title): rotateRecording(reason: .titleChanged, title: title)
        }
    }

    private func startSpeakerTracker(source: MicClient?, directory: URL) {
        func report(_ outcome: SpeakerStartEvent.Outcome) {
            deps.speakerEvent(.init(outcome: outcome, app: source?.appBundleID ?? "unknown", pid: source?.pid ?? 0))
        }
        guard let source, applied.detector.allows(source),
              let app = ["us.zoom.xos": "zoom", "ru.yandex.desktop.telemost": "telemost"][source.appBundleID.lowercased()] else {
            report(.unsupportedApp); return
        }
        guard applied.speakerDetection else { report(.settingOff); return }
        guard deps.screenCaptureGranted() else { report(.noScreenPermission); return }
        do {
            let configuration = SpeakerTrackerConfiguration(
                debugRoot: applied.speakerDebugImages ? SpeakerDebugFiles.root(dataRoot: deps.root) : nil,
                ownNames: applied.speakerOwnNames)
            speakerTracker = try deps.launchSpeaker(SpeakerLaunch(directory: directory, app: app, pid: source.pid, configuration: configuration))
            report(.started)
        } catch {
            report(.launchFailed)
            log.error("speaker tracker launch failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    // Проверка в основном процессе обязательна: статус окна может уже устареть.
    @discardableResult
    func restartIfIdle(launch: () throws -> Void, terminate: () -> Void) -> Bool {
        guard phase == .idle else { return false }
        phase = .recovering // блокирует новый авто/ручной старт до выхода
        detector.stop()
        do { try launch() }
        catch {
            phase = .idle
            lastError = "Не удалось перезапустить CallRecorder: \(error.localizedDescription)"
            syncDetector(); post(); return false
        }
        post(); terminate(); return true
    }

    /// stop() (ремукс) вне main; пока идёт «Сохранение…», новая запись запрещена.
    private func finishRecording() {
        guard let s = session, phase == .recording else { return }
        session = nil
        phase = .saving
        updateTitleMonitoring()
        let tracker = speakerTracker
        speakerTracker = nil
        tracker?.stop()
        deps.releaseSleep()
        save(s, tracker: tracker)
        post()
    }

    private func save(_ s: ActiveSession, tracker: SpeakerTrackerPort?) {
        pendingSaves.insert(s.id)
        let queue: QueuePort? = uploadsActive ? self.queue : nil
        let exec = deps.exec
        let log = self.log
        exec.background { [weak self] in
            var failure: String?
            var saved: SavedRecording?
            let stopped = Result { try s.capture.stop() }
            s.screen?.stopAndWait(timeout: 10)
            tracker?.waitUntilStopped()
            do {
                let result = try stopped.get()
                try JSONFile.write(s.info, to: s.directory.appendingPathComponent("session.json"))
                do { try SpeakerFiles.finalize(in: s.directory, duration: result.durationSec) }
                catch { log.error("speakers finalize failed: \(error.localizedDescription, privacy: .private)") }
                try RecordingStore.writeMeta(dir: s.directory, result: result)
                queue?.enqueue(recordingDirectory: s.directory, recordingId: s.id)
                saved = SavedRecording(id: s.id, durationSec: Int(result.durationSec.rounded()), directory: s.directory)
            } catch {
                failure = "Ошибка при остановке записи: \(error.localizedDescription)"
                // Что успело записаться, восстановится при следующем запуске.
            }
            exec.main { MainActor.assumeIsolated { self?.savingFinished(id: s.id, saved: saved, failure: failure) } }
        }
    }

    /// Окно «Библиотека» сложило в папку записей загруженный аудиофайл: дописываем meta.json и ставим в выгрузку,
    /// как после обычной записи. `ready` — каталог готов к обработке.
    func recordingImported(id: String, ready: @escaping @MainActor (URL) -> Void) {
        let directory = recordingsRoot.appendingPathComponent(id, isDirectory: true)
        let queue: QueuePort? = uploadsActive ? self.queue : nil
        let exec = deps.exec, log = self.log
        exec.background {
            guard let result = RecordingStore.finalizedResult(dir: directory) else { return }
            do { try RecordingStore.writeMeta(dir: directory, result: result) }
            catch { log.error("import meta failed: \(error.localizedDescription, privacy: .public)"); return }
            queue?.enqueue(recordingDirectory: directory, recordingId: id)
            exec.main { MainActor.assumeIsolated { ready(directory) } }
        }
    }

    private func savingFinished(id: String, saved: SavedRecording?, failure: String?) {
        pendingSaves.remove(id)
        let finished = session == nil && pendingSaves.isEmpty
        if finished { phase = .idle }
        if let saved { lastSavedRecording = saved }
        if let failure { lastError = failure }
        post()
        if finished {
            if let done = terminateCompletion { terminateCompletion = nil; done() }
            else { syncDetector() }
        }
    }

    private func captureFailed(_ error: Error, recordingID: String) {
        guard phase == .recording, session?.id == recordingID else { return }
        lastError = "Запись прервана: \(error.localizedDescription)"
        finishRecording()
        detector.reset()
    }

    // MARK: - Сон

    func willSleep() {
        if phase == .recording { finishRecording() }
        detector.reset()
    }

    func didWake() {
        MicUsage.resynchronize()
        detector.reset()   // startDelay отсчитывается заново
        syncDetector()
    }

    // MARK: - Выход

    /// true — нужно дождаться финализации: `done` вызовется, когда запись сохранена.
    func prepareToTerminate(_ done: @escaping () -> Void) -> Bool {
        switch phase {
        case .recording:
            terminateCompletion = done
            finishRecording()
            return true
        case .saving:
            terminateCompletion = done
            return true
        case .recovering, .idle:
            return false
        }
    }

    // MARK: - Системные уведомления

    func observeSystem(includeDistributed: Bool = true) {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        }
        // Окно настроек — отдельный процесс: оно сообщает об изменениях через distributed notification.
        guard includeDistributed else { return }
        DistributedNotificationCenter.default().addObserver(forName: .settingsWindowChanged, object: nil,
                                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }
    }

    // MARK: - Загрузка

    func retryUpload() { if uploadsActive { queue.retryNow() } }

    /// Выключенная выгрузка: пустой список — ни ошибок, ни «в очереди N» в меню и статусе.
    func uploadSnapshot() -> [UploadItemStatus] {
        guard uploadsActive else { return [] }
        uploadLock.lock(); defer { uploadLock.unlock() }
        return uploadStatuses
    }

    /// Почему выгрузка не идёт (для меню и окна управления); nil — включена.
    var uploadDisabledReason: String? {
        if uploadsActive { return nil }
        return applied.s3Upload ? "Выгрузка выключена: S3 не настроен" : "Выгрузка выключена"
    }

    func finishDiagnosticServices() {
        guard diagnostics != nil else { return }
        detector.stop()
        cleanupTimer?.invalidate()
        cleanupTimer = nil
        titleTimer?.invalidate(); titleTimer = nil
        if let queue = deps.queue as? UploadQueue {
            let done = DispatchSemaphore(value: 0)
            Task.detached { await queue.stop(); done.signal() }
            _ = done.wait(timeout: .now() + 5)
        }
    }

    struct StorageUnavailable: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func post() { NotificationCenter.default.post(name: .recordingStateChanged, object: nil) }

    // MARK: - recording_id

    nonisolated static func makeRecordingId(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let suffix = String((0..<4).map { _ in alphabet.randomElement()! })
        return "\(f.string(from: now))-\(suffix)"
    }
}

extension Notification.Name {
    static let recordingStateChanged = Notification.Name("CallRecorder.recordingStateChanged")
    /// Окно настроек живёт в отдельном процессе и сообщает об изменениях через это уведомление.
    static let settingsWindowChanged = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.settingsChanged")
}
