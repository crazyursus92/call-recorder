import AppKit
import CaptureKit
import DetectKit
import UploadKit

struct AppDiagnosticOptions {
    let capture: CaptureDiagnosticOptions
    let withDetector: Bool
    let withQueue: Bool
    let gui: Bool
    let startAfterLaunch: Bool

    init(arguments: [String]) throws {
        guard arguments.count >= 2 else { throw CaptureError.invalid("Нужен --diagnose <outDir>") }
        var core = Array(arguments.prefix(2))
        var flags = Set<String>()
        let allowed: Set<String> = ["--with-detector", "--with-queue", "--gui", "--start-from-main-after-launch"]
        var index = 2
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--seconds", index + 1 < arguments.count {
                core.append(contentsOf: [argument, arguments[index + 1]])
                index += 2
            } else if allowed.contains(argument), flags.insert(argument).inserted {
                index += 1
            } else { throw CaptureError.invalid("Неизвестный, повторный или неполный аргумент: \(argument)") }
        }
        capture = try CaptureDiagnosticOptions(arguments: core)
        withDetector = flags.contains("--with-detector")
        withQueue = flags.contains("--with-queue")
        gui = flags.contains("--gui")
        startAfterLaunch = flags.contains("--start-from-main-after-launch")
    }
}

// Изолированный запуск: обычный AppDelegate, настройки, recovery и реальные загрузки не создаются.
@MainActor
enum AppCaptureDiagnostics {
    static func run(arguments: [String]) -> Int32 {
        do {
            let options = try AppDiagnosticOptions(arguments: arguments)
            let environment = DiagnosticEnvironment(options: options)
            try environment.prepare()
            defer { environment.stop() }
            let eventLoop: CaptureDiagnostics.EventLoop? = options.gui || options.startAfterLaunch ? { seconds, start, running in
                try environment.run(seconds: seconds, start: start, running: running)
            } : nil
            return CaptureDiagnostics.run(options: options.capture, context: { environment.notes }, eventLoop: eventLoop)
        } catch {
            FileHandle.standardError.write(Data("Диагностика: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}

@MainActor
final class DiagnosticEnvironment: NSObject, NSApplicationDelegate {
    private let options: AppDiagnosticOptions
    private let began = ProcessInfo.processInfo.systemUptime
    private(set) var notes: [String] = []
    private var detector: CallDetector?
    private var uploadQueue: UploadQueue?
    private var application: NSApplication?
    private var launched = false
    private var startAfterLaunch: (() -> Void)?

    init(options: AppDiagnosticOptions) { self.options = options }

    private func note(_ message: String) {
        if notes.count >= 128 { notes.removeFirst(32) }
        notes.append(String(format: "+%.3f ", ProcessInfo.processInfo.systemUptime - began) + message)
    }

    func prepare() throws {
        note("pid=\(getpid()), withDetector=\(options.withDetector), withQueue=\(options.withQueue), gui=\(options.gui), startFromMainAfterLaunch=\(options.startAfterLaunch)")
        if options.gui {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.delegate = self
            application = app
            note("NSApplication создан, activationPolicy=accessory")
        }
        if options.withQueue {
            try FileManager.default.createDirectory(at: options.capture.directory, withIntermediateDirectories: true)
            var path = Array(options.capture.directory.appendingPathComponent("queue.XXXXXX").path.utf8CString)
            guard let created = mkdtemp(&path) else { throw CaptureError.invalid("Не удалось создать временный root очереди") }
            let root = URL(fileURLWithPath: String(cString: created), isDirectory: true)
            let queue = UploadQueue(root: root, config: { nil })
            uploadQueue = queue
            queue.start()
            note("UploadQueue запущена: root=\(root.path), config=nil, entries=\(queue.statuses().count)")
        }
        if options.withDetector {
            // Сначала InputWatch, как в приложении: первый HAL-вызов идёт с его utility queue.
            _ = MicUsage.activeClients()
            let detector = CallDetector(config: DetectorConfig())
            self.detector = detector
            detector.onStart = { [weak self] _ in self?.note("CallDetector.onStart (диагностика не запускает вторую запись)") }
            detector.onStop = { [weak self] in self?.note("CallDetector.onStop") }
            let limit = ProcessInfo.processInfo.systemUptime + 10
            let timeout = Timer(timeInterval: 10, repeats: false) { _ in }
            RunLoop.main.add(timeout, forMode: .default)
            defer { timeout.invalidate() }
            while !MicUsage.isReady, ProcessInfo.processInfo.systemUptime < limit {
                _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
            }
            detector.start()
            note("CallDetector запущен до capture: InputWatch.ready=\(MicUsage.isReady), detector.ready=\(detector.isReady), clients=\(MicUsage.activeClients().count)")
        }
        note("Подготовка завершена: mainThread=\(Thread.isMainThread), qos=\(qos_class_self().rawValue). App Nap/QoS не переопределены")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launched = true
        note("applicationDidFinishLaunching: mainThread=\(Thread.isMainThread)")
        if let action = startAfterLaunch {
            startAfterLaunch = nil
            DispatchQueue.main.async { action() }
        }
    }

    func run(seconds: TimeInterval, start: @escaping () throws -> Void, running: @escaping () -> Bool) throws {
        var failure: Error?
        var finished = false
        var recordingDeadline: TimeInterval?
        let launchDeadline = ProcessInfo.processInfo.systemUptime + 10
        let action = { [self] in
            guard !finished else { return }
            note("capture.start вызван: mainThread=\(Thread.isMainThread), appRunning=\(application?.isRunning ?? false), didFinishLaunching=\(launched), qos=\(qos_class_self().rawValue)")
            do {
                try start()
                recordingDeadline = ProcessInfo.processInfo.systemUptime + seconds
                note("capture.start вернулся успешно")
            } catch { failure = error; finished = true; note("capture.start: \(error.localizedDescription)") }
        }
        if options.startAfterLaunch {
            if application != nil { startAfterLaunch = action }
            else {
                note("Без --gui: запуск с DispatchQueue.main после входа в Foundation RunLoop")
                DispatchQueue.main.async { action() }
            }
        } else { action() }

        let poll = Timer(timeInterval: 0.1, repeats: true) { [self] _ in
            MainActor.assumeIsolated {
                if let deadline = recordingDeadline {
                    if !running() || ProcessInfo.processInfo.systemUptime >= deadline { finished = true }
                } else if ProcessInfo.processInfo.systemUptime >= launchDeadline {
                    failure = CaptureError.invalid("Не дождались старта на main после запуска цикла событий")
                    finished = true
                }
                if finished, let application { stopRunLoop(application) }
            }
        }
        RunLoop.main.add(poll, forMode: .common)
        defer { finished = true; poll.invalidate(); startAfterLaunch = nil }
        if !finished {
            if let application { application.run() }
            else {
                while !finished { _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.1)) }
            }
        }
        note("Цикл событий завершён")
        if let failure { throw failure }
    }

    private func stopRunLoop(_ application: NSApplication) {
        application.stop(nil)
        // Разбудить nextEvent после stop(), чтобы run() вернулся и отчёт был дописан.
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            application.postEvent(event, atStart: true)
        }
    }

    func stop() {
        detector?.stop()
        if let uploadQueue {
            let done = DispatchSemaphore(value: 0)
            Task.detached { await uploadQueue.stop(); done.signal() }
            _ = done.wait(timeout: .now() + 5)
        }
        application?.delegate = nil
    }
}
