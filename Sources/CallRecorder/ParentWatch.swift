import Foundation

/// Процессы окон (управление, настройки, онбординг) живут, пока жив основной процесс. Если основной убит (SIGTERM,
/// падение) без штатного `applicationWillTerminate`, окно не должно остаться: иначе `open CallRecorder.app` лишь
/// активирует его, и основной процесс не стартует.
enum ParentWatch {
    static let pidEnv = "CALLRECORDER_PARENT_PID"

    /// Pid основного процесса: из окружения, иначе родитель (если это не launchd).
    static func parentPID(environment: [String: String] = ProcessInfo.processInfo.environment,
                          ppid: pid_t = getppid()) -> pid_t? {
        if let raw = environment[pidEnv], let pid = pid_t(raw), pid > 1 { return pid }
        return ppid > 1 ? ppid : nil
    }

    static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// Вызывает `onExit` один раз, когда процесс `pid` завершится (или сразу, если его уже нет). Без опроса:
    /// kqueue через DispatchSource. Источник нужно держать, пока нужно наблюдение.
    static func watch(pid: pid_t, queue: DispatchQueue = .main, onExit: @escaping () -> Void) -> DispatchSourceProcess {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        var fired = false
        let fire = { guard !fired else { return }; fired = true; source.cancel(); onExit() }
        source.setEventHandler(handler: fire)
        source.resume()
        // Основной мог умереть до регистрации источника — тогда событие не придёт.
        if !isAlive(pid) { queue.async(execute: fire) }
        return source
    }
}
