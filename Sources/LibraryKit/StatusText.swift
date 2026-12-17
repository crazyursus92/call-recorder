import Foundation

public enum StatusTone: Sendable { case neutral, progress, success, warning, error }

public extension ProcessingStatus {
    /// Короткая подпись для строки списка.
    var label: String {
        switch self {
        case .notFinalized: return "Запись не завершена"
        case .notProcessed: return "Не расшифрована"
        case .queued: return "В очереди"
        case .running(let stage, let f):
            let base = "Идёт: \(Formatting.stageTitle(stage))"
            return f.map { "\(base), \(Int($0 * 100)) %" } ?? base
        case .waitingModel: return "Ждёт модель"
        case .failed: return "Ошибка"
        case .cancelled: return "Отменена"
        case .interrupted: return "Прервана"
        case .ready: return "Готово"
        case .noSpeech: return "Речь не распознана"
        case .unsupported: return "Неподдерживаемый формат"
        }
    }

    var symbol: String {
        switch self {
        case .notFinalized: return "record.circle"
        case .notProcessed: return "text.badge.plus"
        case .queued: return "clock"
        case .running: return "waveform"
        case .waitingModel: return "arrow.down.circle"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        case .interrupted: return "pause.circle"
        case .ready: return "checkmark.circle.fill"
        case .noSpeech: return "speaker.slash"
        case .unsupported: return "questionmark.folder"
        }
    }

    var tone: StatusTone {
        switch self {
        case .ready: return .success
        case .running, .queued: return .progress
        case .failed, .unsupported: return .error
        case .waitingModel, .cancelled, .interrupted, .noSpeech: return .warning
        case .notFinalized, .notProcessed: return .neutral
        }
    }

    /// Пояснение для плашки в карточке встречи; nil — плашка не нужна.
    func banner(hasTranscript: Bool) -> String? {
        let old = hasTranscript ? " Ниже показана прежняя расшифровка." : ""
        switch self {
        case .ready: return nil
        case .notFinalized: return "Запись ещё не завершена или в каталоге нет обеих дорожек."
        case .notProcessed: return "Для этой записи расшифровки пока нет."
        case .queued: return "Обработка ждёт своей очереди." + old
        case .running(let stage, let f):
            return "Идёт \(Formatting.stageTitle(stage))" + (f.map { ", \(Int($0 * 100)) %" } ?? "…") + old
        case .waitingModel(let models):
            let list = models.map(\.title).joined(separator: ", ")
            return "Для обработки нужна модель: \(list). Скачайте её, и обработка продолжится." + old
        case .failed(let m): return "Обработка не удалась: \(m)" + old
        case .cancelled: return "Обработка отменена." + old
        case .interrupted: return "Обработка была прервана (приложение закрылось или упало). Её можно продолжить." + old
        case .noSpeech: return "Речь в записи не распознана."
        case .unsupported(let m): return m
        }
    }
}

/// Поиск процесса `--process <dir>`, запущенного очередью, чтобы «Отменить» работало и для фоновой обработки.
public enum ProcessFinder {
    /// Разбор вывода `ps -axo pid=,command=`: pid процессов, у которых аргументы `--process <directory>`.
    public static func pids(in psOutput: String, directory: URL) -> [pid_t] {
        let needle = " --process \(directory.path)"
        return psOutput.split(separator: "\n").compactMap { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            guard let space = s.firstIndex(of: " "), let pid = pid_t(s[..<space]) else { return nil }
            let command = String(s[space...])
            guard command.hasSuffix(needle) || command.contains(needle + " ") else { return nil }
            return pid
        }
    }

    public static func find(directory: URL) -> [pid_t] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,command="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return pids(in: String(decoding: data, as: UTF8.self), directory: directory).filter { $0 != getpid() }
    }

    /// SIGINT всем найденным обработчикам этой записи; возвращает, сколько сигналов отправлено.
    @discardableResult
    public static func interrupt(directory: URL) -> Int {
        let list = find(directory: directory)
        list.forEach { kill($0, SIGINT) }
        return list.count
    }
}
