import AppKit
import os

// URL-схема callrecorder:// для виджетов (мод deskmods вызывает `/usr/bin/open callrecorder://stop`).
// start/stop идемпотентны; каждый split во время записи создаёт следующую часть.

enum URLCommand: String, CaseIterable {
    case start, stop, split, control, library, meeting, models

    static let scheme = "callrecorder"

    /// `callrecorder://<команда>`: без пути, параметров и фрагмента; исключение — `callrecorder://meeting/<recording_id>`.
    /// Остальное — nil (игнор).
    static func parse(_ raw: String) -> URLCommand? {
        guard let c = URLComponents(string: raw), c.scheme?.lowercased() == scheme,
              let host = c.host?.lowercased(), !host.isEmpty, c.query == nil, c.fragment == nil,
              c.user == nil, c.password == nil, c.port == nil, let cmd = URLCommand(rawValue: host) else { return nil }
        if cmd == .meeting { return meetingID(raw) == nil ? nil : .meeting }
        return c.path.isEmpty || c.path == "/" ? cmd : nil
    }

    /// Идентификатор записи из `callrecorder://meeting/<id>` (только `yyyyMMdd-HHmmss-xxxx`).
    static func meetingID(_ raw: String) -> String? {
        guard let c = URLComponents(string: raw), c.scheme?.lowercased() == scheme, c.host?.lowercased() == "meeting" else { return nil }
        var id = c.path
        if id.hasPrefix("/") { id.removeFirst() }
        if id.hasSuffix("/") { id.removeLast() }
        return isRecordingID(id) ? id : nil
    }

    static func isRecordingID(_ s: String) -> Bool {
        s.range(of: #"^[0-9]{8}-[0-9]{6}-[a-z0-9]{4}$"#, options: .regularExpression) != nil
    }
}

/// Что умеет основной процесс для URL-команд (в тестах подменяется).
@MainActor
protocol URLCommandTarget: AnyObject {
    var urlPhase: RecorderController.Phase { get }
    func urlStartRecording()
    func urlStopRecording()
    func urlSplitRecording()
    func urlShowControl()
    func urlShowLibrary(meeting: String?)
    func urlShowModels()
}

extension URLCommandTarget {
    func urlShowLibrary(meeting: String?) {}
    func urlShowModels() {}
}

@MainActor
final class URLCommandRouter {
    enum Outcome: String {
        case started = "started"
        case startDeferred = "deferred until recovery finished"
        case startIgnoredBusy = "ignored: recording or saving"
        case stopped = "stopped"
        case stopCancelledPending = "cancelled deferred start"
        case stopIgnoredNotRecording = "ignored: not recording"
        case controlShown = "control shown"
        case libraryShown = "library shown"
        case modelsShown = "models shown"
        case split, startedFromIdle, ignoredBusy
        case ignoredUnknown = "ignored: unknown command"
        case ignoredDisabled = "ignored: disabled in settings"
    }

    /// Отложенный старт (приложение запущено ссылкой и ещё восстанавливает записи) живёт не дольше этого.
    static let pendingLifetime: TimeInterval = 300

    private let target: URLCommandTarget
    private let enabled: () -> Bool
    private let now: () -> Date
    private let log: (String, String) -> Void
    private(set) var pendingStartSince: Date?

    nonisolated private static let logger = Logger(subsystem: "org.aozhiganov.callrecorder", category: "url")

    init(target: URLCommandTarget, enabled: @escaping () -> Bool, now: @escaping () -> Date = Date.init,
         log: @escaping (String, String) -> Void = { cmd, outcome in
             URLCommandRouter.logger.notice("url command \(cmd, privacy: .public): \(outcome, privacy: .public)")
         }) {
        self.target = target
        self.enabled = enabled
        self.now = now
        self.log = log
    }

    @discardableResult
    func handle(_ raw: String) -> Outcome {
        let cmd = URLCommand.parse(raw)
        let name = cmd?.rawValue ?? "unknown"
        let outcome: Outcome
        if !enabled() {
            outcome = .ignoredDisabled
        } else if let cmd {
            outcome = run(cmd, raw: raw, on: target)
        } else {
            outcome = .ignoredUnknown
        }
        log(name, outcome.rawValue)
        return outcome
    }

    private func run(_ cmd: URLCommand, raw: String, on t: URLCommandTarget) -> Outcome {
        switch cmd {
        case .start:
            switch t.urlPhase {
            case .idle:
                pendingStartSince = nil
                t.urlStartRecording()
                return .started
            case .recovering:
                // Запуск приложения ссылкой: выполнить после инициализации, не потерять.
                pendingStartSince = now()
                return .startDeferred
            case .recording, .saving:
                return .startIgnoredBusy
            }
        case .stop:
            if t.urlPhase == .recording { t.urlStopRecording(); return .stopped }
            if pendingStartSince != nil { pendingStartSince = nil; return .stopCancelledPending }
            return .stopIgnoredNotRecording
        case .control:
            t.urlShowControl()
            return .controlShown
        case .library:
            t.urlShowLibrary(meeting: nil)
            return .libraryShown
        case .meeting:
            t.urlShowLibrary(meeting: URLCommand.meetingID(raw))
            return .libraryShown
        case .models:
            t.urlShowModels()
            return .modelsShown
        case .split:
            switch t.urlPhase {
            case .recording: pendingStartSince = nil; t.urlSplitRecording(); return .split
            case .idle: pendingStartSince = nil; t.urlStartRecording(); return .startedFromIdle
            case .saving, .recovering: return .ignoredBusy
            }
        }
    }

    /// Вызывается при каждом изменении состояния контроллера: выполнить отложенный старт, когда стало можно.
    func stateChanged() {
        guard let since = pendingStartSince else { return }
        let t = target
        switch t.urlPhase {
        case .recovering:
            if now().timeIntervalSince(since) > Self.pendingLifetime { pendingStartSince = nil; log("start", "deferred start expired") }
        case .idle:
            pendingStartSince = nil
            guard enabled() else { log("start", Outcome.ignoredDisabled.rawValue); return }
            if now().timeIntervalSince(since) > Self.pendingLifetime { log("start", "deferred start expired"); return }
            t.urlStartRecording()
            log("start", "started (deferred)")
        case .recording, .saving:
            // Запись уже идёт (например, автозапись) — повторный старт не нужен.
            pendingStartSince = nil
            log("start", "deferred start dropped: already recording")
        }
    }
}

/// Приём ссылок от системы (kAEGetURL). В процессах окон ссылки не исполняются, а пересылаются основному процессу.
@MainActor
final class URLEventReceiver: NSObject {
    private let onURL: (String) -> Void

    init(onURL: @escaping (String) -> Void) {
        self.onURL = onURL
        super.init()
    }

    func install() {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handle(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handle(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else { return }
        onURL(s)
    }
}

/// Процесс окна → основной процесс: ссылка, которую система доставила окну (у них один bundle ID).
enum URLForward {
    static let name = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.url.forward")

    static func post(_ url: String, token: String) {
        guard !token.isEmpty else { return }
        DistributedNotificationCenter.default().postNotificationName(name, object: nil,
                                                                     userInfo: ["url": url, "token": token],
                                                                     deliverImmediately: true)
    }

    static func parse(_ info: [AnyHashable: Any]?, expectedToken: String) -> String? {
        guard !expectedToken.isEmpty, let info, info["token"] as? String == expectedToken else { return nil }
        return info["url"] as? String
    }
}

/// Цель для AppDelegate: запись — контроллер, окно управления — делегат.
@MainActor
final class AppURLTarget: URLCommandTarget {
    private let controller: RecorderController
    private let showControl: () -> Void
    private let showLibrary: (String?) -> Void
    private let showModels: () -> Void
    init(controller: RecorderController, showControl: @escaping () -> Void, showLibrary: @escaping (String?) -> Void = { _ in },
         showModels: @escaping () -> Void = {}) {
        self.controller = controller
        self.showControl = showControl
        self.showLibrary = showLibrary
        self.showModels = showModels
    }
    var urlPhase: RecorderController.Phase { controller.phase }
    func urlStartRecording() { controller.startManually() }
    func urlStopRecording() { controller.stopManually() }
    func urlSplitRecording() { controller.splitManually() }
    func urlShowControl() { showControl() }
    func urlShowLibrary(meeting: String?) { showLibrary(meeting) }
    func urlShowModels() { showModels() }
}
