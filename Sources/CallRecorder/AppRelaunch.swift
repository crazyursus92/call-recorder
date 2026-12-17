import Foundation
import Darwin

// Только явная команда пользователя. Helper ждёт выхода родителя, чтобы не было двух рекордеров.
enum AppRelaunch {
    static let argument = "--relaunch-after-exit"
    static func parentPID(_ args: [String]) -> pid_t? {
        guard args.count == 2, args[0] == argument, let pid = Int32(args[1]), pid > 1 else { return nil }
        return pid
    }
    static func launch() throws -> Process {
        guard Bundle.main.bundleURL.pathExtension == "app", let executable = Bundle.main.executableURL else {
            throw NSError(domain: "CallRecorder.Restart", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Перезапуск доступен только из CallRecorder.app"])
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = [argument, String(getpid())]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
    static func run(_ args: [String]) -> Int32 {
        guard let parent = parentPID(args), Bundle.main.bundleURL.pathExtension == "app",
              getppid() == parent || getppid() == 1 else { return 1 }
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while getppid() == parent {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return 1 }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        opener.arguments = ["-n", Bundle.main.bundleURL.path]
        do { try opener.run(); opener.waitUntilExit(); return opener.terminationStatus }
        catch { return 1 }
    }
}
