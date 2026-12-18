import AppKit
import os
import SettingsBridge
import UploadKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ControlActions {
    nonisolated static let controlLog = Logger(subsystem: "org.aozhiganov.callrecorder", category: "control")
    private var controller: RecorderController!
    private var statusMenu: StatusMenu?
    private var configProvider: ConfigProvider?
    private let launcher = WindowLauncher()
    private let hotKeys = HotKeys()
    private var badge: RecordingBadge?
    private var publicStatus: PublicStatusPublisher?
    private var urlReceiver: URLEventReceiver?
    private var urlRouter: URLCommandRouter?
    private var earlyURLs: [String] = []
    private var hotKeysOK = false
    private var statusPending = false
    /// Фаза в последнем отправленном окну состоянии: её смену отправляем сразу, без паузы.
    private var sentPhase: RecorderController.Phase?
    private var relaunchHelper: Process?
    private let diagnostics: FullAppDiagnostics?
    private var processing: AppProcessing?
    private var extras: ExtrasSync?
    private var api: APIService?
    private var updates: UpdateController?

    init(diagnostics: FullAppDiagnostics? = nil) {
        self.diagnostics = diagnostics
        super.init()
    }

    /// Обработчик ссылок ставится до didFinishLaunching: `open callrecorder://start` при незапущенном приложении
    /// доставит ссылку сразу после запуска — её нельзя потерять.
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard diagnostics == nil else { return }
        let r = URLEventReceiver { [weak self] url in self?.receiveURL(url) }
        r.install()
        urlReceiver = r
    }

    private func receiveURL(_ url: String) {
        if let urlRouter { urlRouter.handle(url) } else { earlyURLs.append(url) }
    }

    /// Карточки людей и копия в S3 всего, кроме звука. Повод для прохода: запуск, изменения очереди
    /// и обработки (recordingStateChanged), правки людей в окне библиотеки (extrasChanged).
    private func startExtras() {
        let extras = AppExtras.make(provider: configProvider)
        self.extras = extras
        DispatchQueue.global(qos: .utility).async {
            AppExtras.refreshPeople()
            extras.schedule(after: 10)
        }
        NotificationCenter.default.addObserver(forName: .recordingStateChanged, object: nil, queue: nil) { _ in
            extras.schedule(after: 30)
        }
        DistributedNotificationCenter.default().addObserver(forName: .extrasChanged, object: nil, queue: nil) { _ in
            extras.schedule(after: 5)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if diagnostics == nil {
            guard BundleMove.closeOldApp() else { exit(0) }
            BundleMove.moveSettingsIfNeeded()
        }
        if diagnostics?.options.disabled.contains(.registerDefaults) != true {
            AppSettings.registerDefaults()
        } else { diagnostics?.note("AppSettings.registerDefaults отключён") }
        if diagnostics == nil {
            // Переключатель «Выгружать в S3» появился в этой версии: включаем, если S3 уже настроен.
            AppSettings.migrateUploadDefault(configured: AppSettings.s3Config() != nil && CredentialStore.load() != nil)
        }
        (controller, configProvider) = RecorderController.live(diagnostics: diagnostics)
        if diagnostics?.options.disabled.contains(.statusItem) != true {
            statusMenu = StatusMenu(controller: controller) { [weak self] in self?.openSettings() }
            statusMenu?.onLibrary = { [weak self] in self?.showLibrary() }
            statusMenu?.onModels = { [weak self] in self?.showModels() }
            diagnostics?.note("NSStatusItem создан")
        } else { diagnostics?.note("NSStatusItem отключён") }
        let distributed = diagnostics?.options.disabled.contains(.distributedObservers) != true
        if diagnostics?.options.disabled.contains(.observeSystem) != true {
            controller.observeSystem(includeDistributed: distributed)
            diagnostics?.note("observeSystem: workspace=true, distributed=\(distributed)")
        } else { diagnostics?.note("RecorderController.observeSystem отключён") }
        if diagnostics?.options.disabled.contains(.controllerStart) == true {
            controller.allowManualRecordingForDiagnostics()
        } else { controller.start() }
        if diagnostics == nil { processing = AppProcessing(controller: controller) }
        if diagnostics == nil, !DiagnosticIsolation.isActive { startExtras() }
        // Плашка записи: окно создаётся только на время записи.
        if diagnostics?.options.disabled.contains(.badge) != true {
            let ctrl = controller!
            let badge = RecordingBadge(state: { BadgeState.from(ctrl) }, prefs: AppSettings.defaults,
                                       screenOn: { ctrl.recordsScreen },
                                       onToggleScreen: { ctrl.setRecordScreen($0) }) { [weak self] in
                self?.controller.stopManually()
            }
            if let diagnostics { badge.trace = { diagnostics.note($0) } }
            badge.observe()
            self.badge = badge
        } else { diagnostics?.note("Плашка записи отключена") }
        // Публичный статус для виджетов: <root>/public/status.json + events.jsonl.
        let ctrl = controller!
        let publisher = PublicStatusPublisher(root: ctrl.root, prefs: AppSettings.defaults) {
            PublicInput.from(ctrl, autoRecord: AppSettings.autoRecord)
        }
        publisher.observe()
        publisher.start()
        publicStatus = publisher
        if !AppSettings.defaults.bool(forKey: Keys.onboardingDone) { launcher.open(WindowProcess.onboardingArg) }
        // Перезапуск нажали в Библиотеке (например, чтобы macOS применила разрешение): открыть её снова.
        else if diagnostics == nil, CommandLine.arguments.contains(AppRelaunch.openLibrary) { showLibrary() }

        hotKeys.onAction = { [weak self] action in
            switch action {
            case .toggleRecording: self?.toggleRecording()
            case .showControl: self?.showLibrary()
            case .toggleBadge: self?.badge?.toggleVisibility()
            }
        }
        if diagnostics?.options.disabled.contains(.hotkeys) != true {
            hotKeysOK = hotKeys.register()
            diagnostics?.note("HotKeys.register result=\(hotKeysOK), registered=\(hotKeys.registered.count)")
        } else { diagnostics?.note("HotKeys отключены") }

        // Команды окна «Библиотека» (отдельный процесс); чужие команды без токена отбрасываются.
        if distributed {
            let token = launcher.token
            DistributedNotificationCenter.default().addObserver(forName: .controlCommand, object: nil,
                                                                queue: .main) { [weak self] n in
                let msg = ControlMessage.parse(n.userInfo, expectedToken: token)
                let raw = n.userInfo?["cmd"] as? String ?? "?"
                MainActor.assumeIsolated {
                    // В журнал: дошло ли нажатие из окна (log show --predicate 'subsystem == "org.aozhiganov.callrecorder"').
                    if msg == nil { AppDelegate.controlLog.notice("control command rejected: \(raw, privacy: .public)") }
                    else if raw != ControlCommand.requestStatus.rawValue { AppDelegate.controlLog.notice("control command: \(raw, privacy: .public)") }
                    guard let self, let msg else { return }
                    ControlRouter.route(msg, to: self)
                }
            }
        } else { diagnostics?.note("Distributed observers отключены") }
        // Статус окну управления — только пока оно открыто.
        NotificationCenter.default.addObserver(forName: .recordingStateChanged, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated {
                self?.scheduleStatus()
                self?.processing?.update()
                self?.updates?.recordingStateChanged()
            }
        }

        // API для программ (по умолчанию выключен); в диагностике не запускается.
        if diagnostics == nil, !DiagnosticIsolation.isActive {
            let api = APIService(control: RecorderAPIControl(controller: controller))
            self.api = api
            // Окно настроек — отдельный процесс: то же уведомление, что получает контроллер.
            DistributedNotificationCenter.default().addObserver(forName: .settingsWindowChanged, object: nil,
                                                                queue: .main) { [weak api] _ in
                MainActor.assumeIsolated { api?.apply() }
            }
            api.apply()
        }

        // Меню готово: можно подтвердить запуск новой версии и включить проверки обновлений.
        if diagnostics == nil, !DiagnosticIsolation.isActive { startUpdates() }

        // URL-команды callrecorder:// (виджеты). Ссылки, пришедшие до этой точки, выполняются сейчас;
        // старт во время recovery откладывается до готовности.
        if diagnostics == nil {
            let target = AppURLTarget(controller: controller, showControl: { [weak self] in self?.showLibrary() },
                                      showLibrary: { [weak self] id in self?.showLibrary(meeting: id) },
                                      showModels: { [weak self] in self?.showModels() })
            let router = URLCommandRouter(target: target,
                                          enabled: { AppSettings.defaults.object(forKey: Keys.urlCommands) as? Bool ?? true })
            urlRouter = router
            NotificationCenter.default.addObserver(forName: .recordingStateChanged, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { router.stateChanged() }
            }
            // Система могла доставить ссылку процессу окна (тот же bundle ID) — он пересылает её сюда с токеном.
            let token = launcher.token
            DistributedNotificationCenter.default().addObserver(forName: URLForward.name, object: nil, queue: .main) { n in
                let url = URLForward.parse(n.userInfo, expectedToken: token)
                MainActor.assumeIsolated { if let url { router.handle(url) } }
            }
            let early = earlyURLs
            earlyURLs = []
            early.forEach { router.handle($0) }
        }

        // Иконка могла не поместиться в строку меню (вырез, много иконок) — один раз открываем библиотеку:
        // запись управляется из её тулбара, а подсказка объясняет, как вернуть значок.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.diagnostics == nil, self.statusMenu?.isItemOnScreen == false else { return }
                self.showLibrary()
            }
        }
        diagnostics?.begin(controller: controller, delegate: self)
    }

    /// Повторный `open` приложения, двойной клик в Finder/Launchpad.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showLibrary()
        return false
    }

    /// Окно «Библиотека» — отдельный процесс; повторный вызов поднимает его (или открывает нужную встречу).
    private func showLibrary(meeting: String? = nil) {
        guard diagnostics == nil else { return }
        launcher.open(WindowProcess.libraryArg, extra: meeting.map { [$0] } ?? [])
    }

    private func showModels() {
        guard diagnostics == nil else { return }
        launcher.open(WindowProcess.libraryArg, extra: [WindowProcess.modelsArg])
    }

    // MARK: Обновления

    private func startUpdates() {
        let ctrl = controller!
        let root = AppSettings.dataRoot
        let update = AppUpdate(root: root)
        let host = UpdateController.Host(
            isBusy: { ctrl.phase != .idle || ctrl.isMigrating },
            modelDownloading: { UpdateController.modelDownloading(root: root) },
            confirmInterrupt: { [weak self] answer in
                self?.alert("Загрузка модели прервётся",
                            "Для обновления приложение перезапустится. Модель придётся скачать заново.",
                            buttons: ["Обновить", "Не сейчас"]) { answer($0 == .alertFirstButtonReturn) }
            },
            exit: { launch in ctrl.restartIfIdle(launch: launch, terminate: { NSApp.terminate(nil) }) })
        let updates = UpdateController(source: update.source, version: update.version, build: update.build,
                                       temporarySignature: update.temporarySignature,
                                       preferences: AppSettings.defaults, host: host)
        updates.onChange = { [weak self] _ in
            self?.statusMenu?.refreshUpdateItem()
            self?.sendUpdateStatus()
        }
        self.updates = updates
        statusMenu?.updateStatus = { [weak updates] in updates?.status }
        statusMenu?.onUpdates = { [weak self] in self?.showUpdates() }
        statusMenu?.refreshUpdateItem()
        DistributedNotificationCenter.default().addObserver(forName: .settingsWindowChanged, object: nil,
                                                            queue: .main) { [weak updates] _ in
            MainActor.assumeIsolated { updates?.schedule() }
        }
        update.confirmStarted()
        if let failure = update.lastFailure() { alert("Обновление не установилось", failure) }
        updates.schedule()
    }

    /// Через RunLoop, а не DispatchQueue: пока окно открыто, главная очередь (детектор, запись) продолжает работать.
    private func alert(_ title: String, _ text: String, buttons: [String] = [],
                       answer: @escaping @MainActor (NSApplication.ModalResponse) -> Void = { _ in }) {
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                let alert = NSAlert()
                alert.messageText = title
                alert.informativeText = text
                for button in buttons { alert.addButton(withTitle: button) }
                NSApp.activate(ignoringOtherApps: true)
                answer(alert.runModal())
            }
        }
    }

    /// Пункт меню: если новой версии ещё не нашли, заодно проверяем.
    private func showUpdates() {
        if updates?.status.canInstall != true { updates?.check() }
        launcher.open(WindowProcess.settingsArg, extra: [WindowProcess.updatesArg])
    }

    func checkForUpdates() { updates?.check() }
    func installUpdate() { updates?.install() }
    func sendUpdateStatus() {
        guard let status = updates?.status else { return }
        DistributedNotificationCenter.default().postNotificationName(.updateStatus, object: nil,
                                                                     userInfo: status.dictionary(), deliverImmediately: true)
    }

    /// Выход во время записи: дождаться финализации, не блокируя main.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let waiting = controller.prepareToTerminate {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return waiting ? .terminateLater : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        api?.stop()
        processing?.stop()
        publicStatus?.stop()
        hotKeys.unregister()
        launcher.terminate()
    }

    func finishDiagnosticRun() {
        guard diagnostics != nil else { return }
        hotKeys.unregister()
        launcher.terminate()
        controller.finishDiagnosticServices()
        diagnostics?.note("HotKeys, helper и диагностические службы остановлены")
    }

    // MARK: ControlActions

    func toggleRecording() {
        controller.toggleManually()
        statusMenu?.updateIcon()
    }

    func setAutoRecord(_ on: Bool) { controller.setAutoRecord(on) }
    func splitRecording() { controller.splitManually() }
    func retryUpload() { controller.retryUpload() }
    func restart() {
        guard diagnostics == nil else { return }
        let reopen = launcher.isRunning(WindowProcess.libraryArg)
        controller.restartIfIdle(launch: { relaunchHelper = try AppRelaunch.launch(reopenLibrary: reopen) }, terminate: { NSApp.terminate(nil) })
    }
    func openSettings() {
        guard diagnostics == nil else { return }
        launcher.open(WindowProcess.settingsArg)
    }

    func openFolder() {
        guard controller.checkStorage() else { return }
        NSWorkspace.shared.open(controller.recordingsRoot)
    }

    /// Команда окна настроек: перенести записи из прежней папки в текущую. Ответ — уведомлением окну.
    func migrateRecordings() {
        guard diagnostics == nil else { return }
        guard let old = AppSettings.previousRecordingsFolder() else {
            MigrationReply.post(state: "done", text: "Нет прежней папки для переноса.")
            return
        }
        controller.settingsChanged()   // папку могли сменить только что: применяем до переноса
        MigrationReply.post(state: "running", text: "Переношу записи…")
        let refusal = controller.migrateRecordings(from: old) { [weak self] report in
            self?.processing?.update(rescan: true)
            // Всё перенесено — прежняя папка больше не нужна кнопке.
            if report.left == 0, RecordingMigration.candidates(in: old).isEmpty {
                AppSettings.defaults.set("", forKey: Keys.recordingsFolderPrevious)
            }
            MigrationReply.post(state: "done", text: report.summary)
        }
        if let refusal { MigrationReply.post(state: "done", text: refusal) }
    }

    func recordingImported(id: String) {
        guard diagnostics == nil else { return }
        controller.recordingImported(id: id) { [weak self] in self?.processing?.request($0) }
    }

    func sendStatus() {
        statusPending = false
        sentPhase = controller.phase
        var s = ControlStatus.make(from: controller, autoRecord: AppSettings.autoRecord, hotkeys: hotKeysOK)
        s.menuIconHidden = statusMenu?.isItemOnScreen == false
        DistributedNotificationCenter.default().postNotificationName(.controlStatus, object: nil,
                                                                     userInfo: ControlChannel.signed(s.dictionary(), token: launcher.token),
                                                                     deliverImmediately: true)
    }

    /// Изменения объединяются за 0,3 с (прогресс загрузки может приходить часто),
    /// а начало и конец записи уходят сразу: кнопка в окне не ждёт лишнего.
    private func scheduleStatus() {
        guard launcher.isRunning(WindowProcess.libraryArg) else { return }
        if ControlStatus.sendsImmediately(sent: sentPhase, now: controller.phase) { sendStatus(); return }
        guard !statusPending else { return }
        statusPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated { if self?.statusPending == true { self?.sendStatus() } }
        }
    }
}
