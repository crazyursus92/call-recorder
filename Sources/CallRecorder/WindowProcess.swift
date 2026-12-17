import AppKit

/// Окна настроек и онбординга живут в отдельном процессе (тот же бинарник с аргументом): AppKit/SwiftUI-кеши окна
/// не возвращаются системе, а выход процесса возвращает всё. Основной процесс в простое остаётся ~12 МБ.
enum WindowProcess {
    static let settingsArg = "--settings"
    static let openWindowNotification = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.child.window.open")
    static let showS3Notification = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.settings.s3")
    static let onboardingArg = "--onboarding"
    static let controlArg = "--control"
    /// «Библиотека»: SwiftUI-окно из отдельной dylib (см. LibraryLoader), основной процесс SwiftUI не загружает.
    static let libraryArg = "--library"
    /// Открыть в библиотеке лист «Модели».
    static let modelsArg = "--models"
    static let libraryOpenNotification = Notification.Name("org.aozhiganov.callrecorder.library.open")
    static let offscreenHintArg = "--offscreen-hint"
    /// Открыть настройки на вкладке «Обновления».
    static let updatesArg = "--updates"

    static var requested: String? {
        CommandLine.arguments.dropFirst().first { $0 == onboardingArg || $0 == controlArg }
    }
}

/// Запускает процессы окон из основного приложения. Два независимых слота: «окно» (настройки/онбординг,
/// взаимоисключающие) и «управление». Повторный вызов выводит уже открытое окно вперёд.
@MainActor
final class WindowLauncher {
    private struct Slot { var process: Process; var kind: String }
    private var slots: [String: Slot] = [:]
    /// Токен команд окна управления: передаётся дочернему процессу через окружение.
    let token = UUID().uuidString

    private var openWindowObserver: NSObjectProtocol?

    init() {
        openWindowObserver = DistributedNotificationCenter.default().addObserver(
            forName: WindowProcess.openWindowNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let token = notification.userInfo?["token"] as? String
            let destination = notification.userInfo?["destination"] as? String
            MainActor.assumeIsolated {
                guard let self, token == self.token else { return }
                switch destination {
                case "models": self.open(WindowProcess.libraryArg, extra: [WindowProcess.modelsArg])
                case "s3": self.open(WindowProcess.settingsArg, extra: ["--pane", "s3"])
                default: break
                }
            }
        }
    }

    deinit {
        if let openWindowObserver { DistributedNotificationCenter.default().removeObserver(openWindowObserver) }
    }

    static func slot(for arg: String) -> String {
        switch arg {
        case WindowProcess.controlArg: return "control"
        case WindowProcess.libraryArg: return "library"
        default: return "window"
        }
    }

    func terminate() {
        slots.values.filter { $0.process.isRunning }.forEach { $0.process.terminate() }
        slots = [:]
    }

    func isRunning(_ arg: String) -> Bool {
        guard let s = slots[Self.slot(for: arg)] else { return false }
        return s.kind == arg && s.process.isRunning
    }

    /// Окружение процесса окна: токен команд и pid основного (окно завершится вместе с ним).
    nonisolated static func childEnvironment(base: [String: String], token: String, parent: pid_t) -> [String: String] {
        var env = base
        env[ControlMessage.tokenEnv] = token
        env[ParentWatch.pidEnv] = String(parent)
        return env
    }

    /// Что сообщить уже открытой библиотеке: лист «Модели» или нужную встречу.
    nonisolated static func libraryRequest(extra: [String], token: String) -> [String: String]? {
        guard let first = extra.first else { return nil }
        return first == WindowProcess.modelsArg ? ["models": "1", "token": token] : ["id": first, "token": token]
    }

    func open(_ arg: String, extra: [String] = []) {
        if DiagnosticIsolation.isActive, arg != WindowProcess.controlArg { return }
        let key = Self.slot(for: arg)
        if let s = slots[key], s.process.isRunning {
            if s.kind == arg {
                // Уже открытая библиотека переключается на нужную встречу, а не перезапускается.
                if arg == WindowProcess.libraryArg, let info = Self.libraryRequest(extra: extra, token: token) {
                    DistributedNotificationCenter.default().postNotificationName(
                        WindowProcess.libraryOpenNotification, object: nil, userInfo: info, deliverImmediately: true)
                }
                if arg == WindowProcess.settingsArg, extra.contains(WindowProcess.updatesArg) {
                    DistributedNotificationCenter.default().postNotificationName(
                        .showUpdatesTab, object: nil, userInfo: nil, deliverImmediately: true)
                }
                if arg == WindowProcess.settingsArg, extra == ["--pane", "s3"] {
                    DistributedNotificationCenter.default().postNotificationName(
                        WindowProcess.showS3Notification, object: nil, userInfo: ["token": token], deliverImmediately: true)
                }
                NSRunningApplication(processIdentifier: s.process.processIdentifier)?.activate()
                return
            }
            s.process.terminate()   // онбординг → настройки и наоборот
        }
        guard let exe = Bundle.main.executableURL else { return }
        let p = Process()
        p.executableURL = exe
        p.arguments = [arg] + extra
        var env = Self.childEnvironment(base: ProcessInfo.processInfo.environment, token: token, parent: getpid())
        if let scope = DiagnosticIsolation.scope {
            env[DiagnosticIsolation.scopeVariable] = scope
            if let disabled = getenv(DiagnosticIsolation.disabledVariable) {
                env[DiagnosticIsolation.disabledVariable] = String(cString: disabled)
            }
            env["CALLRECORDER_HOME"] = AppSettings.dataRoot.path
        }
        p.environment = env
        try? p.run()
        slots[key] = Slot(process: p, kind: arg)
    }
}

/// Приложение-окно: accessory, один NSWindow, выход при закрытии.
@MainActor
final class WindowApp: NSObject, NSApplicationDelegate {
    private let windows = WindowHost()
    private let mode: String
    private var parentWatch: DispatchSourceProcess?
    private var urlReceiver: URLEventReceiver?

    init(mode: String) { self.mode = mode }

    static func run(mode: String) {
        if !DiagnosticIsolation.isDisabled(.registerDefaults) { AppSettings.registerDefaults() }
        let app = NSApplication.shared
        let d = WindowApp(mode: mode)
        app.delegate = d
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(d) { app.run() }
    }

    /// Окно ссылки не исполняет: если система доставила callrecorder:// сюда, пересылаем основному процессу.
    func applicationWillFinishLaunching(_ notification: Notification) {
        let token = ProcessInfo.processInfo.environment[ControlMessage.tokenEnv] ?? ""
        let r = URLEventReceiver { URLForward.post($0, token: token) }
        r.install()
        urlReceiver = r
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.make()   // меню «Правка»: Cmd+C/V/X/A/Z и контекстное «Вставить»
        windows.onClose = { NSApp.terminate(nil) }
        if let parent = ParentWatch.parentPID() {
            parentWatch = ParentWatch.watch(pid: parent) { NSApp.terminate(nil) }
        }
        switch mode {
        case WindowProcess.onboardingArg: showOnboarding()
        case WindowProcess.controlArg: showControl()
        default: break
        }
    }

    private func showControl() {
        let token = ProcessInfo.processInfo.environment[ControlMessage.tokenEnv] ?? ""
        let hint = CommandLine.arguments.contains(WindowProcess.offscreenHintArg)
        let c = ControlContent(token: token, showHint: hint)
        windows.show(title: "Запись звонков", size: NSSize(width: 360, height: hint ? 345 : 305),
                     content: c, view: c.makeView())
        c.connect()
    }

    private func showOnboarding() {
        let c = OnboardingContent(
            openSettings: {
                let token = ProcessInfo.processInfo.environment[ControlMessage.tokenEnv] ?? ""
                if token.isEmpty {
                    SettingsWindowProcess.openStandalone(arguments: [WindowProcess.settingsArg, "--pane", "s3"])
                } else {
                    SettingsWindowProcess.requestWindow("s3")
                }
            },
            done: { [weak self] in
                AppSettings.defaults.set(true, forKey: Keys.onboardingDone)
                self?.windows.close()
            })
        windows.show(title: "Добро пожаловать", size: NSSize(width: 580, height: 640),
                     content: c, view: c.makeView())
    }
}
