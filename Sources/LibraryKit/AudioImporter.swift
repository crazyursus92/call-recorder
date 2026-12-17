import AVFoundation
import Foundation

/// Готовый аудиофайл (диктофон iPhone, чужая запись) превращается в обычную запись: дальше по ней работают
/// расшифровка, плеер, выгрузка и API без особых случаев. Звук целиком идёт в `system.m4a`: по этой дорожке
/// разделяются говорящие. `mic.m4a` той же длины содержит тишину.
public enum AudioImporter {
    public static let appBundle = "import"
    public static let appName = "Загруженный файл"
    static let temporaryPrefix = ".import-"
    static let sampleRate = 48_000

    public enum Failure: Error, Equatable {
        case unreadable, noAudio, folderUnavailable, noSpace, writeFailed

        public var message: String {
            switch self {
            case .unreadable: return "Не удалось прочитать файл. Подходят m4a, mp3, wav, aiff, caf и видео со звуком."
            case .noAudio: return "В файле нет звука."
            case .folderUnavailable: return "Папка записей недоступна."
            case .noSpace: return "Не хватает места на диске."
            case .writeFailed: return "Не удалось сохранить запись в папку записей."
            }
        }
    }

    /// Исходный файл только читается. Запись появляется в папке целиком: до переименования она лежит в скрытом каталоге.
    public static func run(_ source: URL, into recordings: URL, now: Date = Date(),
                           progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: recordings.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure.folderUnavailable
        }
        let asset = AVURLAsset(url: source)
        let tracks: [AVAssetTrack]
        do { tracks = try await asset.loadTracks(withMediaType: .audio) } catch {
            try Task.checkCancellation()
            throw Failure.unreadable
        }
        guard let track = tracks.first(where: \.isEnabled) ?? tracks.first else { throw Failure.noAudio }
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let started = await startDate(of: asset, file: source, now: now)

        let work = recordings.appendingPathComponent(temporaryPrefix + UUID().uuidString, isDirectory: true)
        do { try fm.createDirectory(at: work, withIntermediateDirectories: false) } catch { throw writeFailure(error) }
        var done = false
        defer { if !done { try? fm.removeItem(at: work) } }

        let frames = try convert(track, of: asset, duration: duration, into: work, progress: progress)
        guard frames > 0 else { throw Failure.noAudio }
        do {
            try write(Session(app: appBundle, app_name: appName,
                              window_title: source.deletingPathExtension().lastPathComponent),
                      to: work.appendingPathComponent("session.json"))
            // Последним: по этому файлу запись считается завершённой.
            try write(Capture(status: "finalized", started_at: iso(started),
                              ended_at: iso(started.addingTimeInterval(Double(frames) / Double(sampleRate))),
                              sample_rate: sampleRate, frames: frames),
                      to: work.appendingPathComponent("capture.json"))
            try Task.checkCancellation()
            var target: URL
            repeat { target = recordings.appendingPathComponent(recordingID(started), isDirectory: true) }
                while fm.fileExists(atPath: target.path)
            try fm.moveItem(at: work, to: target)
            done = true
            return target
        } catch let error as CancellationError { throw error } catch { throw writeFailure(error) }
    }

    /// Каталоги, оставшиеся от загрузки, прерванной выходом из приложения.
    public static func removeLeftovers(in recordings: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: recordings.path)) ?? []
        for name in names where name.hasPrefix(temporaryPrefix) && UUID(uuidString: String(name.dropFirst(temporaryPrefix.count))) != nil {
            try? FileManager.default.removeItem(at: recordings.appendingPathComponent(name))
        }
    }

    // MARK: Звук

    /// Читает порциями: длинная запись не попадает в память целиком. Возвращает число кадров на дорожку.
    private static func convert(_ track: AVAssetTrack, of asset: AVAsset, duration: Double, into directory: URL,
                                progress: (Double) -> Void) throws -> Int64 {
        guard let reader = try? AVAssetReader(asset: asset) else { throw Failure.unreadable }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.unreadable }
        reader.add(output)

        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]
        let voice: AVAudioFile, silence: AVAudioFile
        do {
            voice = try AVAudioFile(forWriting: directory.appendingPathComponent("system.m4a"), settings: settings)
            silence = try AVAudioFile(forWriting: directory.appendingPathComponent("mic.m4a"), settings: settings)
        } catch { throw writeFailure(error) }
        let format = voice.processingFormat

        guard reader.startReading() else { throw Failure.unreadable }
        defer { reader.cancelReading() }
        var frames: Int64 = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            try autoreleasepool {
                let count = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
                guard count > 0 else { return }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
                      let empty = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { throw Failure.writeFailed }
                buffer.frameLength = count
                empty.frameLength = count
                guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                                                                   into: buffer.mutableAudioBufferList) == noErr,
                      let samples = empty.floatChannelData else { throw Failure.unreadable }
                samples[0].update(repeating: 0, count: Int(count))
                do { try voice.write(from: buffer); try silence.write(from: empty) } catch { throw writeFailure(error) }
                frames += Int64(count)
            }
            if duration > 0 { progress(min(1, Double(frames) / Double(sampleRate) / duration)) }
        }
        guard reader.status == .completed else { throw Failure.unreadable }
        return frames
    }

    // MARK: Время и служебные файлы

    /// Когда сделана запись: диктофон пишет дату в сам файл; иначе — самая ранняя дата файла.
    private static func startDate(of asset: AVURLAsset, file: URL, now: Date) async -> Date {
        var dates: [Date] = []
        if let item = try? await asset.load(.creationDate), let date = try? await item.load(.dateValue) { dates = [date] }
        if dates.isEmpty, let v = try? file.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]) {
            dates = [v.creationDate, v.contentModificationDate].compactMap { $0 }
        }
        // Нулевые даты контейнеров (1904, 1970) и даты из будущего — не время записи.
        return dates.filter { $0.timeIntervalSince1970 > 946_684_800 && $0 <= now }.min() ?? now
    }

    static func recordingID(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyyMMdd-HHmmss"
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return f.string(from: date) + "-" + String((0..<4).map { _ in alphabet.randomElement()! })
    }

    private struct Session: Encodable { let app: String, app_name: String, window_title: String }
    private struct Capture: Encodable {
        let status: String, started_at: String, ended_at: String, sample_rate: Int, frames: Int64
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    private static func writeFailure(_ error: Error) -> Failure {
        let e = error as NSError
        let posix = (e.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
        let full = (e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError)
            || (e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC)) || posix == Int(ENOSPC)
        return full ? .noSpace : .writeFailed
    }
}
