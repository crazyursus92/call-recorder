import AVFoundation
import CoreAudio
import Foundation

public struct CaptureDiagnosticOptions {
    public let directory: URL
    public let seconds: TimeInterval

    public init(arguments: [String]) throws {
        guard arguments.count == 2 || arguments.count == 4,
              arguments[0] == "--diagnose", !arguments[1].isEmpty,
              !arguments[1].hasPrefix("--") else {
            throw CaptureError.invalid("Использование: CallRecorder --diagnose <outDir> [--seconds N]")
        }
        var duration = 8.0
        if arguments.count == 4 {
            guard arguments[2] == "--seconds", let value = Double(arguments[3]), value.isFinite,
                  value > 0 else { throw CaptureError.invalid("--seconds должен быть конечным положительным числом") }
            duration = value
        }
        directory = URL(fileURLWithPath: arguments[1], isDirectory: true).standardizedFileURL
        seconds = duration
    }
}

struct AudioLevelSummary {
    private(set) var sampleCount: Int64 = 0
    private(set) var peak: Double = 0
    private var sumSquares: Double = 0

    mutating func add(_ samples: UnsafeBufferPointer<Float>) throws {
        for sample in samples {
            guard sample.isFinite else { throw CaptureError.invalid("Неконечный отсчёт PCM") }
            let value = Double(sample)
            peak = max(peak, abs(value))
            sumSquares += value * value
        }
        sampleCount += Int64(samples.count)
    }

    var peakDBFS: Double { peak > 0 ? 20 * log10(peak) : -.infinity }
    var rmsDBFS: Double { sampleCount > 0 && sumSquares > 0 ? 10 * log10(sumSquares / Double(sampleCount)) : -.infinity }
}

struct DiagnosticTrack {
    let frames: Int64
    let decodedFrames: Int64
    let sampleRate: Double
    let channels: UInt32
    let levels: AudioLevelSummary

    static func read(_ url: URL) throws -> Self {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else {
            throw CaptureError.invalid("Не удалось создать буфер анализа")
        }
        var levels = AudioLevelSummary()
        var decodedFrames: Int64 = 0
        while decodedFrames < file.length {
            let count = AVAudioFrameCount(min(Int64(buffer.frameCapacity), file.length - decodedFrames))
            try file.read(into: buffer, frameCount: count)
            guard buffer.frameLength > 0 else { throw CaptureError.invalid("Аудиофайл закончился раньше заявленной длины") }
            guard let channels = buffer.floatChannelData else { throw CaptureError.invalid("Ожидается Float32 PCM") }
            for channel in 0..<Int(buffer.format.channelCount) {
                try levels.add(UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength)))
            }
            decodedFrames += Int64(buffer.frameLength)
        }
        return Self(frames: file.length, decodedFrames: decodedFrames, sampleRate: file.processingFormat.sampleRate,
                    channels: file.processingFormat.channelCount, levels: levels)
    }

    var description: String {
        "frames=\(frames), decodedFrames=\(decodedFrames), durationSec=\(Double(frames) / sampleRate), " +
        "sampleRate=\(sampleRate), channels=\(channels), peakDBFS=\(levels.peakDBFS), rmsDBFS=\(levels.rmsDBFS)"
    }
}

public enum CaptureDiagnostics {
    /// Отчёт о записи, которой управлял обычный RecorderController; повторно start/stop не вызывает.
    public static func writeAppReport(capture: CallCapture?, recording: URL?, output: URL,
                                      context: [String], errors suppliedErrors: [String]) throws -> Int32 {
        var errors = suppliedErrors
        var lines = ["CallRecorder — диагностика полного приложения", "microphone=\(AudioPermissions.microphone().rawValue)",
                     "systemAudio=\(AudioPermissions.systemAudio().rawValue)"] + context
        if let capture {
            let counts = capture.diagnosticCounters
            lines.append("IOProc: callbacks=\(counts.callbacks), inputFrames=\(counts.frames)")
            lines.append("Граф:\n" + capture.diagnosticMessages.joined(separator: "\n"))
            if let error = capture.diagnosticFailure { errors.append(error) }
            if counts.callbacks == 0 || counts.frames == 0 { errors.append("IOProc не передал кадры") }
        } else { lines.append("IOProc: callbacks=0, inputFrames=0"); errors.append("CallCapture не был создан") }
        if let recording {
            lines.append("recordingDirectory=\(recording.path)")
            if let manifest = try? CaptureManifest.read(in: recording) {
                lines.append("capture.json: status=\(manifest.status), frames=\(manifest.frames), durationSec=\(Double(manifest.frames) / 48_000)")
            }
            var lengths: [Int64] = []
            for name in ["mic", "system"] {
                do {
                    let track = try DiagnosticTrack.read(recording.appendingPathComponent("\(name).m4a"))
                    lines.append("\(name): \(track.description)")
                    lengths.append(track.frames)
                    if track.frames == 0 || track.decodedFrames == 0 || track.channels != 1 || track.sampleRate != 48_000 {
                        errors.append("\(name): нет кадров или неожиданный формат")
                    }
                } catch {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: recording.appendingPathComponent("\(name).aac").path)
                    let bytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    lines.append("\(name): ADTS bytes=\(bytes), анализ m4a недоступен: \(error.localizedDescription)")
                    errors.append("\(name): финализированная дорожка недоступна")
                }
            }
            if lengths.count == 2, lengths[0] != lengths[1] { errors.append("Число кадров дорожек различается") }
        }
        lines.append("Ошибки:\n" + (errors.isEmpty ? "нет" : errors.joined(separator: "\n")))
        let code: Int32 = errors.isEmpty ? 0 : 1
        lines.append("exitCode=\(code)")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: output, options: .atomic)
        return code
    }

    public typealias EventLoop = (_ seconds: TimeInterval, _ start: @escaping () throws -> Void,
                                 _ isRunning: @escaping () -> Bool) throws -> Void
    // Вызвать до NSApplication, AppDelegate, UserDefaults и восстановления обычных записей.
    // RunLoop обслуживает только callback onError; UI и запросы TCC здесь не создаются.
    public static func run(arguments: [String]) -> Int32 {
        do { return run(options: try CaptureDiagnosticOptions(arguments: arguments)) }
        catch {
            FileHandle.standardError.write(Data("Диагностика: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    public static func run(options: CaptureDiagnosticOptions, context: () -> [String] = { [] },
                           eventLoop: EventLoop? = nil) -> Int32 {
        let metrics = CaptureProcessMetrics.fromEnvironment()
        defer { metrics?.sample() }
        do { return try perform(options: options, context: context, eventLoop: eventLoop ?? runLoop) }
        catch {
            FileHandle.standardError.write(Data("Диагностика: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private static func runLoop(seconds: TimeInterval, start: () throws -> Void, isRunning: () -> Bool) throws {
        try start()
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        let deadlineTimer = Timer(timeInterval: seconds, repeats: false) { _ in }
        RunLoop.main.add(deadlineTimer, forMode: .default)
        defer { deadlineTimer.invalidate() }
        while isRunning(), ProcessInfo.processInfo.systemUptime < deadline {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: max(0, min(0.1, remaining))))
        }
    }

    private static func perform(options: CaptureDiagnosticOptions, context: () -> [String], eventLoop: EventLoop) throws -> Int32 {
        let fm = FileManager.default
        try fm.createDirectory(at: options.directory, withIntermediateDirectories: true)
        let recording = options.directory.appendingPathComponent("rec", isDirectory: true)
        let reportURL = options.directory.appendingPathComponent("diagnose.txt")
        let inspection = CaptureTrace()
        var report = ["CallRecorder — диагностика \(ISO8601DateFormatter().string(from: Date()))",
                      "requestedSeconds=\(options.seconds)",
                      "microphone=\(AudioPermissions.microphone().rawValue)",
                      "systemAudio=\(AudioPermissions.systemAudio().rawValue)"]
        for (name, selector, scope) in [
            ("input", kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeInput),
            ("output", kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeOutput)
        ] {
            do {
                let device = try readProperty(AudioObjectID(kAudioObjectSystemObject), selector,
                                              initial: AudioDeviceID(0), trace: inspection)
                inspection.record("Default \(name)=\(device)")
                describeAudioDevice(device, scope: scope, trace: inspection)
            } catch { inspection.record("Default \(name): \(error.localizedDescription)", error: true) }
        }
        report.append("\nУстройства и форматы:\n" + inspection.messages.joined(separator: "\n"))
        report.append("\nУсловия запуска:\n" + context().joined(separator: "\n"))
        try Data((report.joined(separator: "\n") + "\nЗапись запускается…\n").utf8).write(to: reportURL, options: .atomic)

        let capture = CallCapture(directory: recording)
        var errors: [String] = []
        var result: CaptureResult?
        capture.onError = { errors.append($0.localizedDescription) }
        do {
            try eventLoop(options.seconds, { try capture.start() }, { capture.isRunning })
            if let error = capture.diagnosticFailure, !errors.contains(error) { errors.append(error) }
            result = try capture.stop()
        } catch { errors.append(error.localizedDescription) }

        report.append("\nГраф:\n" + capture.diagnosticMessages.joined(separator: "\n"))
        let counters = capture.diagnosticCounters
        report.append("IOProc: callbacks=\(counters.callbacks), inputFrames=\(counters.frames)")
        report.append("\nХод запуска:\n" + context().joined(separator: "\n"))
        if let manifest = try? CaptureManifest.read(in: recording) {
            report.append("capture.json: status=\(manifest.status), frames=\(manifest.frames), durationSec=\(Double(manifest.frames) / 48_000)")
        } else { report.append("capture.json: отсутствует; записано 0 кадров") }
        var tracks: [DiagnosticTrack] = []
        for name in ["mic", "system"] {
            if let result {
                do {
                    let track = try DiagnosticTrack.read(name == "mic" ? result.micURL : result.systemURL)
                    report.append("\(name): \(track.description)")
                    tracks.append(track)
                    if track.frames == 0 || track.decodedFrames == 0 || track.channels != 1 || track.sampleRate != 48_000 {
                        errors.append("\(name): нет кадров или неожиданный формат")
                    }
                } catch {
                    report.append("\(name): анализ недоступен: \(error.localizedDescription)")
                    errors.append("\(name): \(error.localizedDescription)")
                }
            } else {
                let source = recording.appendingPathComponent("\(name).aac")
                let bytes = (try? fm.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value ?? 0
                report.append("\(name): ADTS bytes=\(bytes); кадры/длительность/peakDBFS/rmsDBFS недоступны — финализация не выполнена")
            }
        }
        if tracks.count == 2 {
            let difference = Double(tracks[0].frames) / tracks[0].sampleRate - Double(tracks[1].frames) / tracks[1].sampleRate
            report.append("Разница длительностей mic-system: \(difference) с (\(difference * 1000) мс)")
            if tracks[0].frames != tracks[1].frames { errors.append("Число кадров дорожек различается") }
        }
        if result == nil, errors.isEmpty { errors.append("Запись не получена") }
        report.append("\nОшибки:\n" + (errors.isEmpty ? "нет" : errors.joined(separator: "\n")))
        let code: Int32 = errors.isEmpty ? 0 : 1
        report.append("exitCode=\(code)")
        try Data((report.joined(separator: "\n") + "\n").utf8).write(to: reportURL, options: .atomic)
        return code
    }
}
