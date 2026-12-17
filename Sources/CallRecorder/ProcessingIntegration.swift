import AppKit
import Darwin
import IOKit.ps
import ProcessKit
import ProcessingScheduler

enum ProcessingLoader {
    static func run(arguments: [String]) -> Int32 {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let adjacent = executable.deletingLastPathComponent()
        let candidates = [adjacent.deletingLastPathComponent().appendingPathComponent("Frameworks/libProcessingRuntime.dylib"),
                          adjacent.appendingPathComponent("libProcessingRuntime.dylib")]
        let invocation = ProcessingInvocation(arguments: arguments, root: AppSettings.dataRoot,
                                              ownerName: ProcessingPreferences.ownerName)
        guard let library = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let handle = dlopen(library.path, RTLD_NOW | RTLD_LOCAL), let symbol = dlsym(handle, "callrecRunProcessing"),
              let payload = try? ProcessingJSON.encode(invocation) else {
            let issue = ProcessingIssue("runtime_missing", "Не удалось загрузить библиотеку обработки.")
            if var result = try? ProcessingJSON.encode(ProcessingProgress(stage: nil, status: "failed", fraction: nil, error: issue)) {
                result.append(0x0a)
                try? FileHandle.standardOutput.write(contentsOf: result)
            }
            FileHandle.standardError.write(Data((issue.message + "\n").utf8))
            return 1
        }
        typealias Entry = @convention(c) (UnsafePointer<CChar>) -> Int32
        let run = unsafeBitCast(symbol, to: Entry.self)
        return String(decoding: payload, as: UTF8.self).withCString { run($0) }
    }
}

enum ProcessingPreferences {
    static let acOnly = "processingACOnly"
    static let avoidRecording = "processingAvoidRecording"
    static let autoSince = "processingAutoSince"

    static func automaticStart(in preferences: AppPreferences, now: Date = Date()) -> Date {
        if let stored = preferences.object(forKey: autoSince) as? NSNumber,
           stored.doubleValue.isFinite, stored.doubleValue > 0 {
            return Date(timeIntervalSince1970: stored.doubleValue)
        }
        preferences.set(now.timeIntervalSince1970, forKey: autoSince)
        return now
    }

    static func enabled(_ key: String, in preferences: AppPreferences) -> Bool {
        preferences.object(forKey: key) as? Bool ?? true
    }

    static var ownerName: String? {
        let names = AppSettings.defaults.string(forKey: Keys.speakerOwnNames) ?? ""
        return names.split(separator: ",").lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}

@MainActor
final class AppProcessing {
    private let queue: ProcessingQueue
    private weak var controller: RecorderController?
    private var power: CFRunLoopSource?
    private var lastSaved: String?
    private var lastFolder: URL?
    private var lastPreviousFolder: URL?
    private var lastAllowed: Bool?

    init(controller: RecorderController) {
        self.controller = controller
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let automaticStart = ProcessingPreferences.automaticStart(in: AppSettings.defaults)
        queue = ProcessingQueue(executable: executable, root: controller.root, automaticStart: automaticStart)
        power = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<AppProcessing>.fromOpaque(context).takeUnretainedValue().update()
            }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let power { CFRunLoopAddSource(CFRunLoopGetMain(), power, .commonModes) }
        update()
    }

    func update(rescan: Bool = false) {
        guard let controller, controller.phase != .recovering else { return }
        let preferences = AppSettings.defaults
        let information = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let ac = IOPSGetProvidingPowerSourceType(information)?.takeUnretainedValue() as String? == kIOPSACPowerValue
        let allowed = !controller.isMigrating
            && (!ProcessingPreferences.enabled(ProcessingPreferences.acOnly, in: preferences) || ac)
            && (!ProcessingPreferences.enabled(ProcessingPreferences.avoidRecording, in: preferences) || controller.phase == .idle)
        let folder = controller.recordingsRoot.standardizedFileURL
        let previous = AppSettings.previousRecordingsFolder()?.standardizedFileURL
        if lastFolder != folder || lastPreviousFolder != previous || lastAllowed != allowed || rescan {
            lastFolder = folder
            lastPreviousFolder = previous
            lastAllowed = allowed
            queue.update(folder: folder, previous: previous, allowed: allowed, rescan: rescan)
        }
        if let saved = controller.lastSavedRecording, lastSaved != saved.id {
            lastSaved = saved.id
            queue.enqueue(saved.directory)
        }
    }

    /// Явная просьба обработать запись: дата начала не важна.
    func request(_ directory: URL) { queue.enqueue(directory, requested: true) }

    func stop() {
        if let power { CFRunLoopRemoveSource(CFRunLoopGetMain(), power, .commonModes) }
        queue.stop()
    }
}
