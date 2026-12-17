import CaptureKit
import SpeakerRuntime
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    metrics?.sample()
    FileHandle.standardError.write(Data("Ошибка: \(message)\n".utf8))
    exit(1)
}

func printResult(_ result: CaptureResult) throws {
    let frames = Int64((result.durationSec * Double(result.sampleRate)).rounded())
    print("Каталог: \(result.directory.path)")
    print(String(format: "Длительность: %.6f с; частота: %d Гц", result.durationSec, result.sampleRate))
    print("Микрофон: \(frames) кадров; \(result.micURL.path)")
    print("Система:  \(frames) кадров; \(result.systemURL.path)")
    print(try CaptureTrackDurations(micURL: result.micURL, systemURL: result.systemURL).description)
}

let arguments = Array(CommandLine.arguments.dropFirst())
let metrics = ProcessMetrics.fromEnvironment()
defer { metrics?.sample() }
do {
    switch arguments.first {
    case "speakers-ax", "speakers-snap", "speakers-check":
        try runSpeakersCommand(arguments)
    case "clients":
        guard arguments.count == 1 || arguments == ["clients", "--watch"] else {
            fail("Использование: callrec clients [--watch]")
        }
        runClientsCommand(watch: arguments.count == 2)
    case "permissions":
        guard arguments.count == 1 else { fail("Использование: callrec permissions") }
        print("Микрофон: \(AudioPermissions.microphone().rawValue)")
        print("Системный звук: \(AudioPermissions.systemAudio().rawValue)")
    case "recover":
        guard arguments.count == 2 else { fail("Использование: callrec recover <recordingsRoot>") }
        let directories = CaptureRecovery.unfinished(in: URL(fileURLWithPath: arguments[1], isDirectory: true))
        var failed = false
        for directory in directories {
            do { try printResult(CaptureRecovery.recover(directory: directory)) }
            catch {
                failed = true
                FileHandle.standardError.write(Data("\(directory.path): \(error.localizedDescription)\n".utf8))
            }
        }
        print("Незавершённых каталогов: \(directories.count)")
        if failed { exit(1) }
    case "record":
        var seconds: Double?
        var path: String?
        var index = 1
        while index < arguments.count {
            guard index + 1 < arguments.count else { fail("Не задано значение \(arguments[index])") }
            switch arguments[index] {
            case "--seconds":
                guard seconds == nil, let value = Double(arguments[index + 1]), value.isFinite, value > 0 else {
                    fail("--seconds должен быть положительным числом")
                }
                seconds = value
            case "--out":
                guard path == nil, !arguments[index + 1].isEmpty else { fail("Некорректный --out") }
                path = arguments[index + 1]
            default: fail("Неизвестный параметр: \(arguments[index])")
            }
            index += 2
        }
        guard let seconds, let path else { fail("Использование: callrec record --seconds N --out <dir>") }
        let capture = CallCapture(directory: URL(fileURLWithPath: path, isDirectory: true))
        var finished = false
        var fatalError: Error?
        capture.onError = { error in fatalError = error; finished = true }
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        interrupt.setEventHandler { finished = true }
        terminate.setEventHandler { finished = true }
        interrupt.resume()
        terminate.resume()
        try capture.start()
        print("Идёт запись: \(path); остановка через \(seconds) с (Ctrl-C — завершить раньше)")
        fflush(stdout)
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !finished, ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: min(0.1, max(0, deadline - ProcessInfo.processInfo.systemUptime))))
        }
        interrupt.cancel()
        terminate.cancel()
        if let fatalError {
            _ = try? capture.stop()
            throw fatalError
        }
        try printResult(capture.stop())
    case "stress-writer":
        guard arguments.count == 5, arguments[1] == "--seconds", let seconds = Double(arguments[2]),
              arguments[3] == "--out", !arguments[4].isEmpty else {
            fail("Использование: callrec stress-writer --seconds N --out <новый каталог>")
        }
        print("Ускоренный синтетический прогон writer/AAC без HAL; CPU относится к ускоренной обработке")
        let result = try CaptureWriterDiagnostics.run(directory: URL(fileURLWithPath: arguments[4]), seconds: seconds) { seconds in
            print(String(format: "PCM: %.0f с (%.1f мин) на каждой дорожке", seconds, seconds / 60))
            metrics?.sample()
        }
        try printResult(result)
    default:
        fail("Команды: record --seconds N --out <dir> | stress-writer --seconds N --out <dir> | recover <recordingsRoot> | permissions | clients [--watch] | speakers-ax --help | speakers-snap --help | speakers-check --out DIR")
    }
} catch { fail(error.localizedDescription) }
