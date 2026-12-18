import Darwin
import Foundation

/// Карточки людей в `<root>/people/<person_id>.md` (формат Obsidian): шапка, список встреч и заметки.
/// Файлы пересобираются из банка голосов; блок «## Заметки» пишет человек, его приложение сохраняет.
public struct PeopleFiles {
    public static let notesHeading = "## Заметки"
    public let directory: URL
    private let bank: VoiceBank
    private let recordingFolders: [URL]

    public init(root: URL, recordingFolders: [URL]) {
        directory = root.appendingPathComponent("people", isDirectory: true)
        bank = VoiceBank(root: root)
        self.recordingFolders = recordingFolders
    }

    public func url(personId: String) -> URL { directory.appendingPathComponent("\(personId).md") }

    /// Заметки человека из его файла (без заголовка блока).
    public func notes(personId: String) -> String {
        guard let text = try? String(contentsOf: url(personId: personId), encoding: .utf8) else { return "" }
        return Self.notes(in: text)
    }

    /// Дописать заметки (например, при слиянии или переносе карточки). Пустой текст ничего не меняет.
    public func appendNotes(_ extra: String, personId: String) throws {
        let addition = extra.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !addition.isEmpty else { return }
        let current = notes(personId: personId)
        guard !current.contains(addition) else { return }
        let merged = current.isEmpty ? addition : current + "\n\n" + addition
        try sync(notesOverride: [personId: merged])
    }

    /// Пересобрать все карточки. Файлы людей, которых больше нет в банке, удаляются,
    /// но их заметки сначала переходят тем, к кому человек был слит (`movedNotes`: старый id → новый).
    @discardableResult
    public func sync(movedNotes: [String: String] = [:], notesOverride: [String: String] = [:]) throws -> Int {
        let people = try bank.list()
        var meetings = try bank.meetings()
        for (id, recordings) in importedMeetings() {
            guard let current = try bank.resolve(personId: id) else { continue }
            meetings[current] = Array(Set((meetings[current] ?? []) + recordings)).sorted()
        }
        try ensureDirectory()
        var notesById: [String: String] = [:]
        for (from, to) in movedNotes {
            let extra = notes(personId: from).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !extra.isEmpty else { continue }
            let base = notesById[to] ?? notes(personId: to)
            notesById[to] = base.contains(extra) ? base : (base.isEmpty ? extra : base + "\n\n" + extra)
        }
        for (id, text) in notesOverride { notesById[id] = text }
        let titles = MeetingTitles(folders: recordingFolders)
        var keep = Set<String>()
        for person in people {
            let notes = notesById[person.personId] ?? self.notes(personId: person.personId)
            let ids = meetings[person.personId] ?? []
            let text = Self.render(person: person, meetings: ids.map { titles.line(for: $0) }, notes: notes)
            let target = url(personId: person.personId)
            keep.insert(target.lastPathComponent)
            if (try? String(contentsOf: target, encoding: .utf8)) != text {
                try Self.write(text, to: target)
            }
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasSuffix(".md") && !keep.contains(name) && UUID(uuidString: String(name.dropLast(3))) != nil {
            unlink(directory.appendingPathComponent(name).path)
        }
        return people.count
    }

    // MARK: Встречи из перенесённых заметок

    /// Встречи, перенесённые из заметок: у них нет образцов голоса, связь с человеком знает только перенос.
    public var importedIndexURL: URL { directory.appendingPathComponent("imported-meetings.json") }

    public func importedMeetings() -> [String: [String]] {
        guard let data = try? Data(contentsOf: importedIndexURL),
              let index = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return index
    }

    public func addImportedMeetings(_ added: [String: [String]]) throws {
        var index = importedMeetings()
        for (person, recordings) in added { index[person] = Array(Set((index[person] ?? []) + recordings)).sorted() }
        try ensureDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try Self.write(String(decoding: try encoder.encode(index), as: UTF8.self), to: importedIndexURL)
    }

    // MARK: Формат

    static func render(person: VoicePersonSummary, meetings: [String], notes: String) -> String {
        func quoted(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var lines = ["---", "id: \(person.personId)", "name: \(quoted(person.name))"]
        lines.append(person.aliases.isEmpty ? "aliases: []" : "aliases:")
        lines += person.aliases.map { "  - \(quoted($0))" }
        lines += ["type: callrecorder-person", "---", "", "# \(person.name)", ""]
        if !person.aliases.isEmpty { lines += ["Также: " + person.aliases.joined(separator: ", "), ""] }
        lines += ["## Встречи", ""]
        lines += meetings.isEmpty ? ["Пока нет встреч с назначенным голосом."] : meetings.map { "- \($0)" }
        lines += ["", notesHeading, ""]
        let body = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { lines.append(body) }
        return lines.joined(separator: "\n") + "\n"
    }

    static func notes(in text: String) -> String {
        guard let range = text.range(of: "\n" + notesHeading + "\n") else { return "" }
        return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func ensureDirectory() throws {
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    private static func write(_ text: String, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw VoiceBankError.storage }
        close(fd)
        do {
            try Data(text.utf8).write(to: temporary)
            guard Darwin.rename(temporary.path, url.path) == 0 else { throw VoiceBankError.storage }
        } catch { unlink(temporary.path); throw error }
    }
}

/// Названия и даты встреч по папкам записей (meta.json или session.json).
struct MeetingTitles {
    private let folders: [URL]
    init(folders: [URL]) { self.folders = folders }

    func line(for id: String) -> String {
        guard let directory = folders.map({ $0.appendingPathComponent(id, isDirectory: true) })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return Self.date(id) + " · " + id }
        var title: String?
        for (name, key) in [("meta.json", "window_title"), ("session.json", "window_title"), ("import.json", "title")] where title == nil {
            if let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let raw = (object[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                title = raw.replacingOccurrences(of: "\n", with: " ")
            }
        }
        return Self.date(id) + " · " + (title ?? "Встреча") + " (`\(id)`)"
    }

    /// `20261216-132942-91a2` → `2026-12-16`.
    static func date(_ id: String) -> String {
        let digits = Array(id.prefix(8))
        guard digits.count == 8, digits.allSatisfy(\.isNumber) else { return id }
        return "\(String(digits[0..<4]))-\(String(digits[4..<6]))-\(String(digits[6..<8]))"
    }
}
