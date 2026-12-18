import Darwin
import Foundation
import os

/// Автоматический разбор после расшифровки (настройка «Разбирать встречи автоматически», по умолчанию выключена).
/// `--process` после успеха запускает отдельный `CallRecorder --analyze <каталог>` и не ждёт его: очередь расшифровки
/// не стоит, пока сервис думает. Разборы идут по одному (блокировка в каталоге данных); сам разбор — в LibraryRuntime.
enum AnalyzeCLI {
    static let argument = "--analyze"
    static let lockName = "auto-analysis.lock"
    private static let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "analysis")

    static func isEnabled(_ preferences: AppPreferences = AppSettings.defaults) -> Bool {
        preferences.bool(forKey: Keys.autoAnalysis)
    }

    /// Каталог записи из аргументов `--process <каталог> …` или `--analyze <каталог>`.
    static func directory(_ arguments: [String]) -> URL? {
        guard arguments.count >= 2, [argument, "--process"].contains(arguments[0]), !arguments[1].isEmpty,
              !arguments[1].hasPrefix("--") else { return nil }
        return URL(fileURLWithPath: arguments[1], isDirectory: true)
    }

    /// После удачной обработки: запустить разбор, если он включён. Процесс отделён (своя сессия), вывод не нужен.
    static func spawnAfterProcessing(_ arguments: [String], preferences: AppPreferences = AppSettings.defaults) {
        guard isEnabled(preferences), let directory = directory(arguments),
              let executable = Bundle.main.executableURL?.path ?? CommandLine.arguments.first else { return }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [0, 1, 2] { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        let argv = [executable, argument, directory.path].map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        if status != 0 { log.error("auto analysis: spawn failed \(status, privacy: .public)") }
    }

    static func run(arguments: [String]) -> Int32 {
        guard let directory = directory(arguments) else {
            print("Использование: CallRecorder --analyze <каталог записи>")
            return 64
        }
        // Настройку могли выключить, пока ждали очереди.
        guard isEnabled() else { return 0 }
        let lock = open(AppSettings.dataRoot.appendingPathComponent(lockName).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return 1 }
        defer { close(lock) }
        flock(lock, LOCK_EX)
        guard isEnabled() else { return 0 }
        let service = AppSettings.defaults.string(forKey: Keys.analysisService) ?? ""
        return LibraryLoader.runAnalysis([directory.path, service])
    }
}
