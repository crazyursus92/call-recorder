import Foundation

/// Итог встречи для вкладок «Резюме», «Задачи» и «Договорённости».
/// Собирается из сохранённых разборов: шаблон «Резюме» и шаблон «Решения и задачи».
/// Резюме из архива заметок приходит одним текстом с разделами «Резюме», «Решения…» и «Задачи».
public struct MeetingDigest: Equatable, Sendable {
    public enum Part: String, CaseIterable, Sendable { case summary, tasks, decisions }

    /// Текст одной вкладки и разбор, из которого он взят.
    public struct Entry: Equatable, Sendable {
        public var text: String
        public var service: String
        public var model: String?
        public var createdAt: Date
        /// Расшифровка изменилась после разбора.
        public var isStale: Bool
    }

    public var summary: Entry?
    public var tasks: Entry?
    public var decisions: Entry?

    public init(summary: Entry? = nil, tasks: Entry? = nil, decisions: Entry? = nil) {
        self.summary = summary; self.tasks = tasks; self.decisions = decisions
    }

    public subscript(_ part: Part) -> Entry? {
        switch part {
        case .summary: return summary
        case .tasks: return tasks
        case .decisions: return decisions
        }
    }

    public var isEmpty: Bool { summary == nil && tasks == nil && decisions == nil }

    /// Отдельный разбор «Решения и задачи» точнее раздела в общем резюме, поэтому он важнее.
    public static func make(records: [AnalysisRecord], fingerprint: String?) -> MeetingDigest {
        let general = records.first { $0.template == "summary" }
        let dedicated = records.first { $0.template == "decisions" }
        func entry(_ text: String?, _ record: AnalysisRecord) -> Entry? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return Entry(text: text, service: record.service, model: record.model, createdAt: record.createdAt,
                         isStale: fingerprint.map { $0 != record.transcriptSHA256 } ?? false)
        }
        var digest = MeetingDigest()
        if let general {
            let parts = split(general.text)
            digest.summary = entry(parts.isEmpty ? general.text : parts[.summary], general)
            digest.tasks = entry(parts[.tasks], general)
            digest.decisions = entry(parts[.decisions], general)
        }
        if let dedicated {
            let parts = split(dedicated.text)
            if parts.isEmpty {
                digest.decisions = entry(dedicated.text, dedicated) ?? digest.decisions
            } else {
                digest.tasks = entry(parts[.tasks], dedicated) ?? digest.tasks
                digest.decisions = entry(parts[.decisions], dedicated) ?? digest.decisions
            }
        }
        return digest
    }

    /// Текст по известным разделам. Нет ни одного известного заголовка — пустой словарь.
    /// Заголовок раздела в текст вкладки не входит; неизвестные подзаголовки остаются в текущем разделе.
    static func split(_ text: String) -> [Part: String] {
        var result: [Part: [String]] = [:]
        var current: Part?
        var preamble: [String] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if let part = heading(raw) {
                current = part
                if result[part] == nil { result[part] = [] }
                continue
            }
            if let current { result[current, default: []].append(raw) } else { preamble.append(raw) }
        }
        guard !result.isEmpty else { return [:] }
        // Текст до первого заголовка — вступление резюме.
        let intro = preamble.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !intro.isEmpty { result[.summary] = [intro, ""] + (result[.summary] ?? []) }
        return result.mapValues { $0.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Строка-заголовок известного раздела: «## Задачи», «**Решения:**», «Задачи:».
    static func heading(_ line: String) -> Part? {
        var title = line.trimmingCharacters(in: .whitespaces)
        if let mark = title.range(of: "^#{1,6} +", options: .regularExpression) {
            title = String(title[mark.upperBound...])
        } else if title.hasPrefix("**"), title.hasSuffix("**") || title.hasSuffix("**:") || title.hasSuffix(":**") {
            title = title.replacingOccurrences(of: "*", with: "")
        } else if title.hasSuffix(":"), title.count <= 40 {
            // Простая строка «Задачи:» — только для известных слов, иначе это текст.
        } else {
            return nil
        }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: " :*_")).lowercased()
        guard !title.isEmpty, title.count <= 60 else { return nil }
        if title.hasPrefix("резюме") || title.hasPrefix("summary") || title.hasPrefix("итог") || title.hasPrefix("кратк") {
            return .summary
        }
        if title.hasPrefix("решени") || title.hasPrefix("договор") || title.hasPrefix("decision") { return .decisions }
        if title.hasPrefix("задач") || title.hasPrefix("action") || title.hasPrefix("tasks") { return .tasks }
        return nil
    }
}
