import AppKit
import Darwin
import SpeakerCore
import os

struct SpeakerStartEvent: Equatable {
    enum Outcome: String { case started, settingOff = "setting-off", noScreenPermission = "no-screen-permission", unsupportedApp = "unsupported-app", launchFailed = "launch-failed" }
    let outcome: Outcome
    let app: String
    let pid: pid_t
    static func log(_ event: Self) {
        Logger(subsystem: "org.aozhiganov.callrecorder", category: "speakers").notice(
            "tracker start=\(event.outcome.rawValue, privacy: .public) app=\(event.app, privacy: .public) pid=\(event.pid, privacy: .public)")
    }
}

struct SpeakerLaunch {
    let directory: URL; let app: String; let pid: pid_t
    var configuration = SpeakerTrackerConfiguration()
}
protocol SpeakerTrackerPort: AnyObject {
    func stop()
    func waitUntilStopped()
}
final class SpeakerTrackerProcess: SpeakerTrackerPort {
    private let process = Process()
    init(_ launch: SpeakerLaunch) throws {
        process.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--speaker-tracker", launch.directory.path, "--app", launch.app, "--pid", String(launch.pid)]
        var environment = ProcessInfo.processInfo.environment
        environment[SpeakerTrackerConfiguration.environmentKey] = String(decoding: try JSONEncoder().encode(launch.configuration), as: UTF8.self)
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
    }
    func stop() { if process.isRunning { process.terminate() } }
    // Только фоновая очередь: JSON финализируется после последней записи дочернего процесса.
    func waitUntilStopped() {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }
}
enum SpeakerTrackerLoader {
    static func run(arguments: [String]) -> Int32 {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let candidates = [executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Frameworks/libSpeakerRuntime.dylib"),
                          executable.deletingLastPathComponent().appendingPathComponent("libSpeakerRuntime.dylib")]
        guard let library = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let handle = dlopen(library.path, RTLD_NOW | RTLD_LOCAL), let entry = dlsym(handle, "callrecRunSpeakerTracker"),
              let data = try? JSONEncoder().encode(arguments), let json = String(data: data, encoding: .utf8) else {
            FileHandle.standardError.write(Data("Не удалось загрузить SpeakerRuntime\n".utf8)); return 1
        }
        typealias Entry = @convention(c) (UnsafePointer<CChar>) -> Int32
        let run = unsafeBitCast(entry, to: Entry.self)
        return json.withCString { run($0) }
    }
}
enum SpeakerPermission {
    static var granted: Bool { CGPreflightScreenCaptureAccess() }
    static func request() {
        if !granted && !AppSettings.defaults.bool(forKey: "speakerScreenPermissionRequested") {
            AppSettings.defaults.set(true, forKey: "speakerScreenPermissionRequested")
            _ = CGRequestScreenCaptureAccess()
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
    }
}
@MainActor
final class SpeakerAccessView: NSView {
    private let label: NSTextField
    private let restartHint: NSTextField
    private let permissionGranted: () -> Bool
    private let requestPermission: () -> Void
    private let restart: (() -> Void)?
    private var requested = false
    private var canRestart = false
    private var reportedPermission: Bool?
    private var observer: NSObjectProtocol?
    private lazy var button = UI.button("Разрешить запись экрана…", self, #selector(request))
    private(set) lazy var restartButton = UI.button("Перезапустить", self, #selector(performRestart))
    var showsRestartHint: Bool { !restartHint.isHidden }
    init(width: CGFloat = 480, permissionGranted: @escaping () -> Bool = { SpeakerPermission.granted },
         requestPermission: @escaping () -> Void = SpeakerPermission.request, restart: (() -> Void)? = nil) {
        label = UI.hint("", width: width)
        restartHint = UI.hint("Выдали право? Перезапустите CallRecorder", width: width)
        self.permissionGranted = permissionGranted; self.requestPermission = requestPermission; self.restart = restart
        super.init(frame: .zero)
        let stack = UI.vstack([label, button, restartHint, restartButton], spacing: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false; addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)])
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    @objc private func request() { requestAccess() }
    func requestAccess() { requested = true; requestPermission(); refresh() }
    func update(canRestart: Bool, granted: Bool?) {
        self.canRestart = canRestart; reportedPermission = granted; refresh()
    }
    @objc func performRestart() {
        guard requested, canRestart else { return }
        restart?()
    }
    private func refresh() {
        let granted = reportedPermission ?? permissionGranted()
        label.stringValue = granted ? "Определение говорящих: право «Запись экрана» выдано" : "Определение говорящих: нужно право «Запись экрана»"
        button.isHidden = granted
        restartHint.isHidden = !requested
        restartButton.isHidden = !requested || !canRestart || restart == nil
        restartButton.isEnabled = requested && canRestart && restart != nil
    }
}
