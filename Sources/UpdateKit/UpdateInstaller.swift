import AppKit
import CryptoKit
import Darwin
import Foundation

public struct UpdateFailure: Codable {
    public let build: Int
    public let attempt: UUID
    public let message: String
}

public enum UpdateInstaller {
    public static let argument = "--install-update"

    private struct Journal: Codable {
        let attempt: UUID
        let appPath: String
        let oldBuild: Int
        let newBuild: Int
        var rollbackMessage: String? = nil
    }

    private struct Started: Codable {
        let attempt: UUID
        let build: Int
    }

    private struct Failures: Codable {
        var blocked: Set<Int> = []
        var last: UpdateFailure?
    }

    struct Child {
        let isRunning: () -> Bool
        let stop: () -> Void
    }

    struct Runtime {
        var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
        var parentIsRunning: (pid_t) -> Bool = { getppid() == $0 }
        var launch: (URL, UpdateConfig) throws -> Child = UpdateInstaller.launchApp
        var swap: (URL, URL) throws -> Void = UpdatePaths.swap
        var allowTemporary = false
    }

    public static func launchHelper(_ p: PreparedUpdate) throws {
        guard let config = currentConfiguration(), UpdatePaths.systemPath(Bundle.main.bundleURL).path == p.currentApp.path,
              p.newApp.path == UpdatePaths.newApp(in: UpdatePaths.attempt(p.attempt, in: config.workDirectory)).path else {
            throw UpdatePaths.pathError
        }
        try UpdatePaths.location(config.appURL, work: config.workDirectory, allowTemporary: false)
        try UpdatePaths.require(p.newApp, type: S_IFDIR)
        let executable = try UpdateBundle.Info(config.appURL).executable
        let process = Process()
        process.executableURL = executable
        process.arguments = [argument, String(getpid()), p.attempt.uuidString]
        process.currentDirectoryURL = config.workDirectory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw UpdateError(code: "helper", message: "Не удалось запустить помощник обновления.") }
        // Помощник уже исполняет старый бинарник. Обмен меняет имена папок, а
        // отображённый в память файл остаётся доступен до выхода процесса.
    }

    public static func run(_ args: [String]) -> Int32 {
        guard args.count == 3, args[0] == argument, let parent = pid_t(args[1]), parent > 1,
              getppid() == parent || getppid() == 1, let attempt = UUID(uuidString: args[2]),
              let config = currentConfiguration() else { return 1 }
        do {
            try install(attempt: attempt, parent: parent, config: config, runtime: Runtime())
            return 0
        } catch { return 1 }
    }

    public static func confirmStarted(config: UpdateConfig) {
        do {
            guard let journal = try journal(in: config.workDirectory), journal.appPath == config.appURL.path,
                  journal.newBuild == config.build, try UpdateBundle.Info(config.appURL).build == config.build,
                  try !isBlocked(config.build, config: config) else { return }
            try UpdatePaths.writeJSON(Started(attempt: journal.attempt, build: config.build),
                                     to: startedFile(in: config.workDirectory))
        } catch { return }
    }

    public static func lastFailure(config: UpdateConfig) -> UpdateFailure? {
        guard let failure = try? failures(in: config.workDirectory).last else { return nil }
        let receipt = config.workDirectory.appendingPathComponent("reported-" + failure.attempt.uuidString)
        let fd = open(receipt.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        close(fd)
        return failure
    }

    static func lock(in work: URL) throws -> UpdateLock {
        try UpdatePaths.locked(work.appendingPathComponent("install.lock"))
    }

    static func isBlocked(_ build: Int, config: UpdateConfig) throws -> Bool {
        try failures(in: config.workDirectory).blocked.contains(build)
    }

    static func clean(config: UpdateConfig, runtime: Runtime = Runtime()) throws {
        let work = config.workDirectory
        try UpdatePaths.work(work)
        let handle = try lock(in: work)
        defer { withExtendedLifetime(handle) {} }
        try recover(config: config, runtime: runtime)
        let last = try failures(in: work).last
        for url in try FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
            if UpdatePaths.attemptID(url.lastPathComponent) != nil {
                try UpdatePaths.require(url, type: S_IFDIR)
                do {
                    let lease = try UpdatePaths.locked(url.appendingPathComponent("lease"))
                    defer { withExtendedLifetime(lease) {} }
                    try UpdatePaths.remove(url)
                } catch let error as UpdateError where error.code == "busy" { continue }
            } else if url.lastPathComponent.hasPrefix("reported-"),
                      let id = UUID(uuidString: String(url.lastPathComponent.dropFirst(9))), last?.attempt != id {
                try UpdatePaths.remove(url)
            }
        }
    }

    static func install(attempt: UUID, parent: pid_t, config: UpdateConfig, runtime: Runtime) throws {
        let work = config.workDirectory
        let directory = UpdatePaths.attempt(attempt, in: work)
        let app = config.appURL
        let staged = UpdatePaths.newApp(in: directory)
        try UpdatePaths.location(app, work: work, allowTemporary: runtime.allowTemporary)
        try UpdatePaths.require(staged, type: S_IFDIR)
        let handle = try lock(in: work)
        defer { withExtendedLifetime(handle) {} }

        var build = config.build
        var parentExited = false
        do {
            guard try journal(in: work) == nil else { throw UpdatePaths.busy }
            guard wait(seconds: 30, runtime: runtime, until: { !runtime.parentIsRunning(parent) }) else {
                throw UpdateError(code: "parent", message: "Текущее приложение не вышло за 30 секунд.")
            }
            parentExited = true
            guard let proof = try UpdatePaths.readJSON(UpdateManifest.Proof.self, at: directory.appendingPathComponent("proof.json")) else {
                throw UpdatePaths.pathError
            }
            let manifest = try UpdateManifest.verified(data: proof.data, signature: proof.signature, keys: config.keys)
            build = manifest.build
            guard manifest.bundleID == config.bundleID, manifest.build > config.build, manifest.supportsCurrentOS,
                  try !isBlocked(build, config: config) else {
                throw UpdateError(code: "ineligible", message: "Эта сборка не подходит для установки.")
            }
            try UpdatePaths.location(app, work: work, allowTemporary: runtime.allowTemporary)
            try UpdatePaths.require(staged, type: S_IFDIR)
            guard try UpdateBundle.Info(app).build == config.build else { throw UpdatePaths.pathError }
            let archive = directory.appendingPathComponent("update.zip")
            try UpdatePaths.require(archive, type: S_IFREG)
            try verifyArchive(archive, manifest: manifest)
            try UpdatePaths.remove(staged.deletingLastPathComponent())
            let candidate = try Updater.unpack(archive, in: directory)
            try UpdatePaths.remove(startedFile(in: work))
            let journal = Journal(attempt: attempt, appPath: app.path, oldBuild: config.build, newBuild: build)
            // До обмена рабочая копия лежит в attempt, после обмена там лежит
            // прежняя версия. По журналу и номеру сборки можно различить оба
            // состояния после обрыва. По основному пути всегда есть приложение.
            // Если помощник был убит и новая сборка совсем не запускается,
            // прежний CallRecorder.app можно вернуть из attempt-…/app в updates.
            try UpdatePaths.writeJSON(journal, to: journalFile(in: work))
            _ = try UpdateBundle.verify(candidate, current: app, manifest: manifest)
            try runtime.swap(app, candidate)
            let child = try runtime.launch(app, config)
            do {
                let deadline = runtime.now() + 60
                while child.isRunning() {
                    if try confirmed(journal, in: work) {
                        // Подтверждение уже на диске. Если уборка прервётся,
                        // следующая проверка завершит её по журналу.
                        try? finish(journal, in: work)
                        return
                    }
                    guard runtime.now() < deadline else {
                        throw UpdateError(code: "start_timeout", message: "Новая версия не подтвердила запуск за 60 секунд.")
                    }
                    runtime.sleep(0.1)
                }
                throw UpdateError(code: "start_exit", message: "Новая версия завершилась до подтверждения запуска.")
            } catch {
                child.stop()
                throw error
            }
        } catch {
            // Если после отказа по основному пути снова доступна прежняя
            // версия, запускаем её даже при сбое записи причины или уборки.
            defer {
                if parentExited, let installed = try? UpdateBundle.Info(app),
                   installed.id == config.bundleID, installed.build == config.build {
                    _ = try? runtime.launch(app, config)
                }
            }
            if let pending = try journal(in: work), pending.attempt == attempt {
                let installed = try UpdateBundle.Info(app)
                if installed.build == pending.newBuild {
                    try rollback(pending, config: config, runtime: runtime, message: error.localizedDescription)
                } else {
                    try recover(config: config, runtime: runtime)
                }
            }
            if try failures(in: work).last?.attempt != attempt {
                try record(build: build, attempt: attempt, message: error.localizedDescription, block: false, in: work)
            }
            throw error
        }
    }

    private static func verifyArchive(_ archive: URL, manifest: UpdateManifest) throws {
        let file = try FileHandle(forReadingFrom: archive)
        defer { try? file.close() }
        var hash = SHA256()
        var size: Int64 = 0
        while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty {
            guard Int64(chunk.count) <= manifest.size - size else {
                throw UpdateError(code: "size", message: "Размер архива изменился после загрузки.")
            }
            size += Int64(chunk.count)
            hash.update(data: chunk)
        }
        guard size == manifest.size else {
            throw UpdateError(code: "size", message: "Размер архива изменился после загрузки.")
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == manifest.sha256.lowercased() else {
            throw UpdateError(code: "hash", message: "Контрольная сумма архива изменилась после загрузки.")
        }
    }

    private static func wait(seconds: TimeInterval, runtime: Runtime, until ready: () -> Bool) -> Bool {
        let deadline = runtime.now() + seconds
        while !ready() {
            if runtime.now() >= deadline { return false }
            runtime.sleep(0.1)
        }
        return true
    }

    /// Через Launch Services, как обычный запуск: иначе macOS может отнести разрешения новой версии
    /// к процессу помощника, который сразу выходит.
    private static func launchApp(_ app: URL, config: UpdateConfig) throws -> Child {
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.activates = false
        options.addsToRecentItems = false
        if let home = ProcessInfo.processInfo.environment["CALLRECORDER_HOME"], !home.isEmpty {
            options.environment = ["CALLRECORDER_HOME": home]
        }
        let launched = LaunchResult()
        NSWorkspace.shared.openApplication(at: app, configuration: options) { running, _ in
            launched.finish(running?.processIdentifier)
        }
        guard let pid = launched.wait(seconds: 30), pid > 1 else {
            throw UpdateError(code: "start", message: "Не удалось запустить приложение после обмена.")
        }
        return Child(isRunning: { kill(pid, 0) == 0 }, stop: {
            guard kill(pid, SIGKILL) == 0 else { return }
            for _ in 0..<50 where kill(pid, 0) == 0 { Thread.sleep(forTimeInterval: 0.1) }
        })
    }

    /// Ответ Launch Services приходит на фоновой очереди.
    private final class LaunchResult: @unchecked Sendable {
        private let ready = DispatchSemaphore(value: 0)
        private var pid: pid_t?
        func finish(_ value: pid_t?) { pid = value; ready.signal() }
        func wait(seconds: TimeInterval) -> pid_t? {
            ready.wait(timeout: .now() + seconds) == .success ? pid : nil
        }
    }

    private static func recover(config: UpdateConfig, runtime: Runtime) throws {
        let work = config.workDirectory
        guard let pending = try journal(in: work) else { return }
        guard pending.appPath == config.appURL.path else { throw UpdatePaths.pathError }
        let installed = try UpdateBundle.Info(config.appURL)
        guard installed.id == config.bundleID else { throw UpdatePaths.pathError }
        switch installed.build {
        case pending.oldBuild:
            // Обрыв до обмена или сразу после обратного обмена. Прежняя версия на месте.
            if let message = pending.rollbackMessage {
                try record(build: pending.newBuild, attempt: pending.attempt, message: message, block: true, in: work)
            }
            try finish(pending, in: work)
        case pending.newBuild:
            if pending.rollbackMessage == nil, try confirmed(pending, in: work) {
                try finish(pending, in: work)
            } else {
                try rollback(pending, config: config, runtime: runtime,
                             message: "Установка обновления прервалась до подтверждения запуска.")
            }
        default: throw UpdatePaths.pathError
        }
    }

    private static func rollback(_ pending: Journal, config: UpdateConfig, runtime: Runtime, message: String) throws {
        let work = config.workDirectory
        let app = config.appURL
        let backup = UpdatePaths.newApp(in: UpdatePaths.attempt(pending.attempt, in: work))
        try UpdatePaths.location(app, work: work, allowTemporary: runtime.allowTemporary)
        let old = try UpdateBundle.Info(backup)
        guard old.id == config.bundleID, old.build == pending.oldBuild else { throw UpdatePaths.pathError }
        let current = try UpdateBundle.Info(app)
        guard current.id == config.bundleID, current.build == pending.newBuild else { throw UpdatePaths.pathError }
        try UpdateBundle.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", backup.path],
                             error: UpdateError(code: "codesign", message: "Подпись прежнего приложения не прошла проверку."))
        var pending = pending
        pending.rollbackMessage = pending.rollbackMessage ?? message
        // Причина переживёт обрыв на обратном обмене. Если том заполнен,
        // всё равно возвращаем прежнее приложение.
        try? UpdatePaths.writeJSON(pending, to: journalFile(in: work))
        try runtime.swap(app, backup)
        try record(build: pending.newBuild, attempt: pending.attempt, message: pending.rollbackMessage ?? message,
                   block: true, in: work)
        try finish(pending, in: work)
    }

    private static func finish(_ pending: Journal, in work: URL) throws {
        try UpdatePaths.remove(journalFile(in: work))
        try UpdatePaths.remove(UpdatePaths.attempt(pending.attempt, in: work))
    }

    private static func confirmed(_ pending: Journal, in work: URL) throws -> Bool {
        let started = try UpdatePaths.readJSON(Started.self, at: startedFile(in: work))
        return started?.attempt == pending.attempt && started?.build == pending.newBuild
    }

    private static func record(build: Int, attempt: UUID, message: String, block: Bool, in work: URL) throws {
        var failures = try failures(in: work)
        if block { failures.blocked.insert(build) }
        failures.last = UpdateFailure(build: build, attempt: attempt, message: message)
        try UpdatePaths.writeJSON(failures, to: failureFile(in: work))
    }

    private static func currentConfiguration() -> UpdateConfig? {
        let overridden = ProcessInfo.processInfo.environment["CALLRECORDER_HOME"]
        let root = overridden.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("CallRecorder", isDirectory: true)
        return UpdateConfig(bundle: .main, root: root)
    }

    private static func journal(in work: URL) throws -> Journal? {
        try UpdatePaths.readJSON(Journal.self, at: journalFile(in: work))
    }

    private static func failures(in work: URL) throws -> Failures {
        try UpdatePaths.readJSON(Failures.self, at: failureFile(in: work)) ?? Failures()
    }

    private static func journalFile(in work: URL) -> URL { work.appendingPathComponent("exchange.json") }
    private static func startedFile(in work: URL) -> URL { work.appendingPathComponent("started.json") }
    private static func failureFile(in work: URL) -> URL { work.appendingPathComponent("last-error.json") }
}
