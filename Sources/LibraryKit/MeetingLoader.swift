import Darwin
import Foundation

/// Чтение одной записи для списка. Всё синхронное и дешёвое: несколько небольших JSON, расшифровка не читается
/// (кроме крошечного файла — пустой результат определяется по размеру).
public enum MeetingLoader {
    static let stageOrder = ["transcribe-mic", "transcribe-system", "diarize", "identify", "export"]
    public static let emptyTranscriptLimit = 8192

    public static func load(_ directory: URL, folder: FolderKind, now: Date = Date(),
                            formatter: ISO8601DateFormatter = ISO8601DateFormatter()) -> MeetingSummary? {
        let id = directory.lastPathComponent
        guard MeetingID.isValid(id) else { return nil }
        let fm = FileManager.default
        func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

        let meta = RawJSON.decode(RawMeta.self, from: file("meta.json"))
        let session = RawJSON.decode(RawSession.self, from: file("session.json"))
        let capture = RawJSON.decode(RawCapture.self, from: file("capture.json"))

        let started = LibraryDates.parse(meta?.startedAt, using: formatter)
            ?? LibraryDates.parse(capture?.startedAt, using: formatter) ?? MeetingID.date(id) ?? now
        var duration = meta?.durationSec ?? 0
        if duration <= 0, let frames = capture?.frames, let rate = capture?.sampleRate, rate > 0 { duration = frames / rate }
        let bundle = meta?.app ?? session?.app ?? "manual"
        let appName = meta?.appName ?? session?.appName ?? (bundle == "manual" ? "Вручную" : bundle)
        // У перенесённой из заметок встречи название есть в import.json, даже если в meta.json его нет.
        let imported = meta?.windowTitle == nil && session?.windowTitle == nil
            ? RawJSON.decode(RawImport.self, from: file("import.json")) : nil
        let rawTitle = (MeetingTitle.read(directory) ?? meta?.windowTitle ?? session?.windowTitle ?? imported?.title)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false ? rawTitle : nil) ?? "Встреча \(shortDate(started))"
        let rawSplit = meta?.split ?? session?.split
        let split = rawSplit.map { SplitLinks(previousID: $0.previousId, nextID: $0.nextId) }
            .flatMap { $0.previousID == nil && $0.nextID == nil ? nil : $0 }

        let hasAudio = fm.fileExists(atPath: file("mic.m4a").path) && fm.fileExists(atPath: file("system.m4a").path)
        let transcriptURL = file("transcript.json")
        let transcriptSize = (try? fm.attributesOfItem(atPath: transcriptURL.path)[.size] as? Int) ?? nil
        let hasTranscript = transcriptSize != nil

        let processing = RawJSON.decode(RawProcessing.self, from: file("processing.json"))
        let processingExists = fm.fileExists(atPath: file("processing.json").path)
        let status = status(directory: directory, finalized: capture?.status == "finalized" && hasAudio,
                            processingExists: processingExists, processing: processing,
                            transcriptSize: transcriptSize, transcriptURL: transcriptURL)
        return MeetingSummary(id: id, directory: directory, folder: folder, title: title, startedAt: started,
                              durationSec: duration, appBundle: bundle, appName: appName, split: split, status: status,
                              hasTranscript: hasTranscript, hasAudio: hasAudio, asrModel: processing?.asrModel)
    }

    static func status(directory: URL, finalized: Bool, processingExists: Bool, processing: RawProcessing?,
                       transcriptSize: Int?, transcriptURL: URL) -> ProcessingStatus {
        guard processingExists else {
            if transcriptSize != nil { return .ready }   // расшифровка без состояния (скопирована вручную)
            return finalized ? .notProcessed : .notFinalized
        }
        guard let processing, let stages = processing.stages else {
            return .unsupported("Файл processing.json повреждён или написан неизвестным форматом.")
        }
        if let schema = processing.schema, schema != 1 {
            return .unsupported("Состояние обработки создано более новой версией приложения (схема \(schema)). Обновите приложение.")
        }
        func state(_ name: String) -> RawStage { stages[name] ?? RawStage() }
        for name in stageOrder {
            let s = state(name)
            switch s.status ?? "pending" {
            case "succeeded", "disabled": continue
            case "running":
                return RecordingLockProbe.isHeld(directory) ? .running(stage: name, fraction: nil) : .interrupted
            case "blocked":
                if s.error?.code == "model_missing" { return .waitingModel(missingModels(processing: processing)) }
                return .failed(s.error?.message ?? "Этап заблокирован.")
            case "failed": return .failed(s.error?.message ?? "Ошибка обработки.")
            case "cancelled": return .cancelled
            default:
                // Ожидает: если владелец блокировки есть, процесс уже между этапами.
                return RecordingLockProbe.isHeld(directory) ? .running(stage: name, fraction: nil) : .queued
            }
        }
        if let size = transcriptSize, size < emptyTranscriptLimit,
           let t = try? TranscriptLoader.load(transcriptURL), t.segments.isEmpty { return .noSpeech }
        return transcriptSize == nil ? .failed("Расшифровка не найдена. Повторите обработку.") : .ready
    }

    /// Какие комплекты нужны этой записи и ещё не установлены (подсказка; истина — у процесса обработки).
    static func missingModels(processing: RawProcessing) -> [ModelRef] {
        let wanted = [processing.asrModel ?? "large-v3-turbo", "community-1"]
        let missing = wanted.map(ModelRef.init).filter { !ModelStore.isInstalled($0) }
        return missing.isEmpty ? wanted.map(ModelRef.init) : missing
    }

    static func shortDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM, HH:mm"
        return f.string(from: d)
    }
}

/// Занята ли запись процессом обработки: проверка `flock` на `.processing.lock`, файл не создаётся.
public enum RecordingLockProbe {
    public static func isHeld(_ directory: URL) -> Bool {
        let path = directory.appendingPathComponent(".processing.lock").path
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }
}

public enum ModelStore {
    /// Корень данных: `$CALLRECORDER_HOME`, иначе Application Support/CallRecorder.
    public static var dataRoot: URL {
        if let raw = getenv("CALLRECORDER_HOME"), raw.pointee != 0 {
            return URL(fileURLWithPath: String(cString: raw), isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CallRecorder", isDirectory: true)
    }

    /// `<root>/models/<engine>/<id>/<revision>/inventory.json`: наличие комплекта (полную проверку делает процесс обработки).
    /// Скрытые каталоги (недокачанные установки) и ссылки не считаются.
    public static func isInstalled(_ model: ModelRef, root: URL = dataRoot) -> Bool {
        let dir = root.appendingPathComponent("models/\(model.engine)/\(model.id)", isDirectory: true)
        let revisions = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return revisions.contains { name in
            guard !name.hasPrefix(".") else { return false }
            let url = dir.appendingPathComponent(name + "/inventory.json")
            guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return v.isRegularFile == true && v.isSymbolicLink != true
        }
    }
}
