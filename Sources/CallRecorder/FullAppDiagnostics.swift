import AppKit
import CaptureKit
import DetectKit
import UploadKit
import os

enum DiagnosticComponent: String, CaseIterable {
    case sound = "--no-sound"
    case sleepAssertion = "--no-sleep-assertion"
    case hotkeys = "--no-hotkeys"
    case statusItem = "--no-status-item"
    case controlWindow = "--no-control-window"
    case recovery = "--no-recovery"
    case detector = "--no-detector"
    case queue = "--no-queue"
    case observeSystem = "--no-observe-system"
    case distributedObservers = "--no-distributed-observers"
    case configProvider = "--no-config-provider"
    case registerDefaults = "--no-register-defaults"
    case controllerStart = "--no-controller-start"
    case badge = "--no-badge"
}

struct FullAppDiagnosticOptions {
    let directory: URL
    let seconds: TimeInterval
    let startAfter: TimeInterval
    let disabled: Set<DiagnosticComponent>
    let directCapture: Bool
    /// Сколько секунд жить после возврата в idle (замер памяти после записи).
    let linger: TimeInterval

    init(arguments: [String]) throws {
        guard arguments.count >= 2, arguments[0] == "--diagnose-app",
              !arguments[1].isEmpty, !arguments[1].hasPrefix("--") else {
            throw CaptureError.invalid("Использование: --diagnose-app <outDir> [--seconds N] [--start-after S] [--linger S] [--direct-capture] [--no-…]")
        }
        var seconds = 8.0, startAfter = 3.0, linger = 0.0
        var disabled = Set<DiagnosticComponent>()
        var directCapture = false
        var seen = Set<String>()
        var index = 2
        while index < arguments.count {
            let flag = arguments[index]
            guard seen.insert(flag).inserted else { throw CaptureError.invalid("Повторный флаг: \(flag)") }
            if let component = DiagnosticComponent(rawValue: flag) {
                disabled.insert(component); index += 1
            } else if flag == "--direct-capture" {
                directCapture = true; index += 1
            } else if ["--seconds", "--start-after", "--linger"].contains(flag), index + 1 < arguments.count,
                      let value = Double(arguments[index + 1]), value.isFinite,
                      flag == "--seconds" ? value > 0 : value >= 0 {
                if flag == "--seconds" { seconds = value } else if flag == "--linger" { linger = value } else { startAfter = value }
                index += 2
            } else { throw CaptureError.invalid("Неизвестный или некорректный аргумент: \(flag)") }
        }
        directory = URL(fileURLWithPath: arguments[1], isDirectory: true).standardizedFileURL
        self.seconds = seconds; self.startAfter = startAfter; self.disabled = disabled
        self.directCapture = directCapture
        self.linger = linger
    }
}

// Нет UploadQueue, её actor, сетевого monitor и операций с очередью на диске.
final class DisabledDiagnosticQueue: QueuePort {
    var onChange: (@Sendable ([UploadItemStatus]) -> Void)?
    func enqueue(recordingDirectory: URL, recordingId: String) {}
    func start() {}
    func retryNow() {}
    func cleanup(retentionDays: Int, recordings: URL) {}
    func configChanged() {}
    func statuses() -> [UploadItemStatus] { [] }
    func suspend() {}
    func hold(recordingId: String) -> Bool { true }
    func relocate(recordingId: String, to directory: URL) {}
    func release(recordingId: String) {}
    func discard(recordingIds: [String]) {}
}

@MainActor
final class DisabledDiagnosticDetector: DetectorPort {
    var onStart: ((MicClient) -> Void)?
    var onStop: (() -> Void)?
    var isCallActive: Bool { false }
    var isReady: Bool { true }
    func start() {}
    func stop() {}
    func update(config: DetectorConfig) {}
    func suppressUntilMicReleased() {}
    func reset() {}
}

@MainActor
final class FullAppDiagnostics {
    let options: FullAppDiagnosticOptions
    private let began = ProcessInfo.processInfo.systemUptime
    private let logger = Logger(subsystem: "org.aozhiganov.callrecorder", category: "diagnose-app")
    private var notes: [String] = []
    private var errors: [String] = []
    private var capture: CallCapture?
    private var recording: URL?
    private var timer: Timer?
    private var attempted = false
    private var stopRequested = false
    private var ended = false
    private var startDeadline: TimeInterval = 0
    private var stopDeadline: TimeInterval = 0
    private var idleSince: TimeInterval?
    private weak var controller: RecorderController?
    private weak var delegate: AppDelegate?

    init(options: FullAppDiagnosticOptions) { self.options = options }

    static func run(arguments: [String]) -> Int32 {
        do {
            let options = try FullAppDiagnosticOptions(arguments: arguments)
            let fm = FileManager.default
            let home = options.directory.appendingPathComponent("home", isDirectory: true)
            guard !fm.fileExists(atPath: home.path) else { throw CaptureError.invalid("Для диагностики нужен новый каталог: home уже существует") }
            try fm.createDirectory(at: home, withIntermediateDirectories: true)
            setenv("CALLRECORDER_HOME", home.path, 1)
            setenv(DiagnosticIsolation.scopeVariable, UUID().uuidString, 1)
            setenv(DiagnosticIsolation.disabledVariable, options.disabled.map(\.rawValue).sorted().joined(separator: ","), 1)
            let diagnostics = FullAppDiagnostics(options: options)
            diagnostics.note("CALLRECORDER_HOME=\(home.path); preferences=in-memory; S3 config=nil; notifications isolated")
            diagnostics.note("seconds=\(options.seconds), startAfter=\(options.startAfter), directCapture=\(options.directCapture), disabled=\(options.disabled.map(\.rawValue).sorted())")
            try Data("Диагностика полного приложения запущена; отчёт ожидает завершения.\n".utf8)
                .write(to: options.directory.appendingPathComponent("diagnose.txt"), options: .atomic)
            let app = NSApplication.shared
            let delegate = AppDelegate(diagnostics: diagnostics)
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            return try withExtendedLifetime(delegate) {
                app.run()
                if options.directCapture, diagnostics.capture?.isRunning == true { diagnostics.stopDirectCapture() }
                delegate.finishDiagnosticRun()
                diagnostics.timer?.invalidate()
                if !diagnostics.ended { diagnostics.errors.append("Цикл приложения закончился до завершения диагностики") }
                if let error = diagnostics.controller?.lastError { diagnostics.errors.append(error) }
                return try CaptureDiagnostics.writeAppReport(capture: diagnostics.capture, recording: diagnostics.recording,
                    output: options.directory.appendingPathComponent("diagnose.txt"), context: diagnostics.notes, errors: diagnostics.errors)
            }
        } catch {
            FileHandle.standardError.write(Data("Диагностика приложения: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    func note(_ message: String) {
        let counts = capture?.diagnosticCounters ?? (callbacks: 0, frames: 0)
        let entry = String(format: "+%.3f ", ProcessInfo.processInfo.systemUptime - began) + message +
            " [callbacks=\(counts.callbacks), inputFrames=\(counts.frames)]"
        if notes.count >= 256 { notes.removeFirst(64) }
        notes.append(entry)
        logger.info("\(entry, privacy: .public)")
    }

    func captureCreated(_ capture: CallCapture, directory: URL) {
        self.capture = capture; recording = directory
        note("CallCapture создан: \(directory.lastPathComponent)")
    }

    func begin(controller: RecorderController, delegate: AppDelegate) {
        self.controller = controller; self.delegate = delegate
        startDeadline = ProcessInfo.processInfo.systemUptime + options.startAfter
        note("Обычный AppDelegate запущен; phase=\(controller.phase)")
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard let controller, let delegate, !ended else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !attempted, now >= startDeadline {
            attempted = true
            note("Запланированный старт: direct=\(options.directCapture), mainThread=\(Thread.isMainThread), appRunning=\(NSApp.isRunning), phase=\(controller.phase), qos=\(qos_class_self().rawValue)")
            if options.directCapture {
                guard startDirectCapture() else { finish(); return }
            } else {
                delegate.toggleRecording()
                if !controller.isRecording {
                    errors.append("Запланированный toggle не начал запись: phase=\(controller.phase)")
                    finish(); return
                }
            }
            stopDeadline = ProcessInfo.processInfo.systemUptime + options.seconds
        }
        guard attempted else { return }
        if options.directCapture {
            if now >= stopDeadline || capture?.isRunning != true {
                stopDirectCapture()
                finish()
            }
            return
        }
        if !stopRequested, now >= stopDeadline {
            stopRequested = true
            note("Запланированная остановка: phase=\(controller.phase)")
            if controller.isRecording { delegate.toggleRecording() }
        }
        // Watchdog тоже приводит к saving → idle: дождаться штатного завершения stop/метаданных.
        guard controller.phase == .idle else { return }
        let since = idleSince ?? now
        if idleSince == nil { idleSince = now; note("Запись завершена; ожидание \(options.linger) с") }
        if now - since >= options.linger { finish() }
    }

    private func startDirectCapture() -> Bool {
        let directory = options.directory.appendingPathComponent("home/recordings/direct", isDirectory: true)
        let capture = CallCapture(directory: directory)
        captureCreated(capture, directory: directory)
        capture.onError = { [weak self] error in
            MainActor.assumeIsolated {
                self?.errors.append(error.localizedDescription)
                self?.note("Прямой CallCapture.onError: \(error.localizedDescription)")
            }
        }
        do {
            note("Прямой capture.start begin; без RecorderController.beginRecording")
            try capture.start()
            note("Прямой capture.start вернулся")
            return true
        } catch {
            errors.append("Прямой capture.start: \(error.localizedDescription)")
            return false
        }
    }

    private func stopDirectCapture() {
        guard !stopRequested, let capture else { return }
        stopRequested = true
        note("Прямой capture.stop begin: mainThread=\(Thread.isMainThread)")
        do { _ = try capture.stop() }
        catch { errors.append("Прямой capture.stop: \(error.localizedDescription)") }
        note("Прямой capture.stop завершён")
    }

    private func finish() {
        guard !ended else { return }
        ended = true; timer?.invalidate()
        note("Диагностика завершена: phase=\(String(describing: controller?.phase))")
        NSApp.stop(nil)
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(event, atStart: true)
        }
    }
}
