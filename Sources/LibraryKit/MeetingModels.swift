import Foundation

/// Идентификатор записи: `yyyyMMdd-HHmmss-xxxx`.
public enum MeetingID {
    public static func isValid(_ s: String) -> Bool {
        let p = Array(s.utf8)
        guard p.count == 20, p[8] == 0x2d, p[15] == 0x2d else { return false }
        for (i, c) in p.enumerated() {
            switch i {
            case 8, 15: continue
            case 0..<8, 9..<15: if !(0x30...0x39).contains(c) { return false }
            default: if !((0x30...0x39).contains(c) || (0x61...0x7a).contains(c)) { return false }
            }
        }
        return true
    }

    /// Локальное время старта из самого идентификатора (запасной вариант без capture.json).
    public static func date(_ id: String) -> Date? {
        guard isValid(id) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.date(from: String(id.prefix(15)))
    }
}

public enum FolderKind: String, Sendable { case current, previous }

public struct SplitLinks: Equatable, Sendable {
    public var previousID: String?
    public var nextID: String?
    public init(previousID: String? = nil, nextID: String? = nil) { self.previousID = previousID; self.nextID = nextID }
}

/// Модель, которую нужно скачать; `sizeText` — человекочитаемая оценка для кнопки.
public struct ModelRef: Equatable, Hashable, Sendable {
    public let id: String
    public var engine: String { id == "community-1" ? "fluidaudio" : "whisperkit" }
    public var title: String {
        switch id {
        case "large-v3-turbo": return "Whisper large-v3-turbo"
        case "large-v3": return "Whisper large-v3"
        case "community-1": return "Разделение собеседников"
        default:
            guard let folder = Self.folderParts(id) else { return id }
            return folder.megabytes.map { "Whisper \(folder.name) (\($0) МБ)" } ?? "Whisper \(folder.name)"
        }
    }
    /// Размеры измерены на установленных комплектах (turbo 614 МБ, community-1 22 МБ); large-v3 — оценка по имени папки (947 МБ).
    public var sizeText: String { megabytes.map { Formatting.modelSize(megabytes: $0) } ?? "несколько ГБ" }
    /// Оценка размера комплекта в МБ; nil — размер неизвестен («несколько ГБ»).
    var megabytes: Int? {
        switch id {
        case "large-v3-turbo": return 614
        case "large-v3": return 947
        case "community-1": return 22
        default: return Self.folderParts(id)?.megabytes
        }
    }
    public init(_ id: String) { self.id = id }

    /// Допустимый id: буквы, цифры, «.», «_», «-», не начинается с точки, до 128 байт (как ModelID в ProcessKit).
    public static func isValidID(_ s: String) -> Bool {
        let b = s.utf8
        guard (1...128).contains(b.count), b.first != 46 else { return false }
        return b.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }
    }

    /// Имя папки новой модели «openai_whisper-<name>_<size>MB» → название и размер; размер может отсутствовать.
    static func folderParts(_ id: String) -> (name: String, megabytes: Int?)? {
        guard id.hasPrefix("openai_whisper-") else { return nil }
        var name = String(id.dropFirst("openai_whisper-".count))
        var megabytes: Int?
        if name.hasSuffix("MB"), let us = name.lastIndex(of: "_"),
           let n = Int(name[name.index(after: us)..<name.index(name.endIndex, offsetBy: -2)]), n > 0 {
            megabytes = n
            name = String(name[..<us])
        }
        return name.isEmpty ? nil : (name, megabytes)
    }
}

/// Состояние обработки записи, как его видит список и карточка.
public enum ProcessingStatus: Equatable, Sendable {
    case notFinalized             // запись ещё идёт или нет дорожек
    case notProcessed             // processing.json нет
    case queued                   // этапы ждут запуска
    case running(stage: String?, fraction: Double?)
    case waitingModel([ModelRef])
    case failed(String)
    case cancelled
    case interrupted              // этап «идёт», но владельца блокировки нет
    case ready
    case noSpeech
    case unsupported(String)

    public var isRunning: Bool { if case .running = self { return true }; return false }
    public var isFinished: Bool { self == .ready || self == .noSpeech }
}

public struct MeetingSummary: Identifiable, Equatable, Sendable {
    public var id: String
    public var directory: URL
    public var folder: FolderKind
    public var title: String
    public var startedAt: Date
    public var durationSec: Double
    public var appBundle: String
    public var appName: String
    public var split: SplitLinks?
    public var status: ProcessingStatus
    public var hasTranscript: Bool
    public var hasAudio: Bool
    /// Выбранная модель Whisper из processing.json (нужна для подсказки «скачать модель»).
    public var asrModel: String?

    /// Показывается в списке: название встречи или «Встреча <дата>».
    public var displayTitle: String { title }
    /// Идёт повторная обработка поверх прежней расшифровки.
    public var isReprocessing: Bool { hasTranscript && (status.isRunning || status == .queued) }
}

public enum Formatting {
    public static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
    public static func duration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s) с" }
        let minutes = Int((Double(s) / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60) ч \(minutes % 60) мин" : "\(minutes) мин"
    }
    public static func stageTitle(_ stage: String?) -> String {
        switch stage {
        case "transcribe-mic": return "расшифровка микрофона"
        case "transcribe-system": return "расшифровка собеседников"
        case "diarize": return "разделение собеседников"
        case "identify": return "определение имён"
        case "export": return "сохранение результата"
        case "install-model": return "загрузка модели"
        case "check-models": return "проверка обновлений"
        case "remove-model": return "удаление модели"
        default: return "обработка"
        }
    }

    /// Размер комплекта модели: «около 22 МБ», «около 0,6 ГБ» (от половины гигабайта — в ГБ).
    public static func modelSize(megabytes: Int) -> String {
        let mb = max(0, megabytes)
        if mb < 512 { return "около \(mb) МБ" }
        let gb = String(format: "%.1f", Double(mb) / 1024).replacingOccurrences(of: ".", with: ",")
        return "около \(gb) ГБ"
    }
}
