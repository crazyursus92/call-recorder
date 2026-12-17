import Darwin
import Foundation

/// Запуск CLI с изолированной группой процессов и одновременным чтением обоих потоков вывода.
enum CLIRunner {
    struct Output {
        let stdout: Data
        let stderr: Data
        let status: Int32
    }

    private final class Child: @unchecked Sendable {
        private let pid: pid_t
        private let lock = NSLock()
        private var stopped: Error?
        private var reaped = false
        private var drainDeadline: DispatchTime = .distantFuture

        init(pid: pid_t) {
            self.pid = pid
        }

        func stop(_ error: Error) {
            lock.lock()
            defer { lock.unlock() }
            guard stopped == nil else { return }
            stopped = error
            if !reaped { kill(-pid, SIGKILL) }
        }

        func wait() -> Int32 {
            // До waitpid PID лидера занят. Завершаем оставшихся детей до его освобождения.
            var info = siginfo_t()
            var result: Int32
            repeat {
                result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
            } while result == -1 && errno == EINTR

            lock.lock()
            defer { lock.unlock() }
            reaped = true
            // Потомок с setsid может удерживать дескрипторы открытыми после выхода лидера.
            drainDeadline = .now() + .seconds(1)
            guard result == 0 else { return 1 }
            kill(-pid, SIGKILL)
            var status: Int32 = 0
            repeat {
                result = waitpid(pid, &status, 0)
            } while result == -1 && errno == EINTR
            guard result == pid else { return 1 }
            let signal = status & 0x7f
            return signal == 0 ? (status >> 8) & 0xff : 128 + signal
        }

        func checkStopped() throws {
            lock.lock()
            defer { lock.unlock() }
            if let stopped { throw stopped }
        }

        func canTransfer() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped == nil && .now() < drainDeadline
        }
    }

    static func run(executable: String,
                    arguments: [String],
                    stdin: Data?,
                    timeout: TimeInterval,
                    environment: [String: String],
                    currentDirectory: URL? = nil) async throws -> Output {
        try Task.checkCancellation()
        guard timeout > 0 else { throw LLMError.timeout(timeout) }

        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        let writer = input.fileHandleForWriting
        for handle in [writer, output.fileHandleForReading, errors.fileHandleForReading] {
            guard fcntl(handle.fileDescriptor, F_SETFL, O_NONBLOCK) != -1 else { throw launchError }
        }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw launchError }
        let pid = try spawn(executable: executable, arguments: arguments, environment: environment,
                            currentDirectory: currentDirectory, descriptors: [
                                input.fileHandleForReading.fileDescriptor,
                                output.fileHandleForWriting.fileDescriptor,
                                errors.fileHandleForWriting.fileDescriptor,
                            ])
        let child = Child(pid: pid)
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()

        let timer = DispatchWorkItem { child.stop(LLMError.timeout(timeout)) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
        defer { timer.cancel() }

        return try await withTaskCancellationHandler {
            async let write: Void = inBackground {
                send(stdin, to: writer, child: child)
            }
            async let stdout = inBackground { collect(output.fileHandleForReading, child: child) }
            async let stderr = inBackground { collect(errors.fileHandleForReading, child: child) }
            async let status = inBackground { child.wait() }
            let result = await Output(stdout: stdout, stderr: stderr, status: status)
            await write
            try child.checkStopped()
            return result
        } onCancel: {
            child.stop(CancellationError())
        }
    }

    private static func waitForIO(_ fd: Int32, events: Int16, child: Child) -> Bool {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while child.canTransfer() {
            let ready = poll(&descriptor, 1, 50)
            if ready > 0 { return child.canTransfer() }
            if ready < 0 && errno != EINTR { return false }
        }
        return false
    }

    private static func send(_ data: Data?, to handle: FileHandle, child: Child) {
        defer { try? handle.close() }
        guard let data, !data.isEmpty else { return }
        let fd = handle.fileDescriptor
        data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count && waitForIO(fd, events: Int16(POLLOUT), child: child) {
                let count = Darwin.write(fd, start.advanced(by: offset), bytes.count - offset)
                if count > 0 {
                    offset += count
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    return
                }
            }
        }
    }

    private static func collect(_ handle: FileHandle, child: Child) -> Data {
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var data = Data()
        while waitForIO(fd, events: Int16(POLLIN), child: child) {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                break
            }
        }
        return data
    }

    private static func inBackground<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: work())
            }
        }
    }

    private static var launchError: LLMError {
        .notAvailable("Не удалось запустить CLI. Проверьте путь к программе в настройках.")
    }

    private static func spawn(executable: String, arguments: [String], environment: [String: String],
                              currentDirectory: URL?, descriptors: [Int32]) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw launchError }
        defer { posix_spawnattr_destroy(&attributes) }
        // Группа создаётся до выполнения CLI. Остальные дескрипторы приложения закрываются при exec.
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else { throw launchError }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw launchError }
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let currentDirectory {
            guard posix_spawn_file_actions_addchdir_np(&actions, currentDirectory.path) == 0 else {
                throw launchError
            }
        }
        for (target, source) in descriptors.enumerated() {
            guard posix_spawn_file_actions_adddup2(&actions, source, Int32(target)) == 0 else {
                throw launchError
            }
        }

        let argv = ([executable] + arguments).map { strdup($0) }
        let envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { (argv + envp).forEach { free($0) } }
        guard !argv.contains(nil), !envp.contains(nil) else { throw launchError }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &actions, &attributes, argv + [nil], envp + [nil]) == 0 else {
            throw launchError
        }
        return pid
    }
}
