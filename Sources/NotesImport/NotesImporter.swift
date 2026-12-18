import CryptoKit
import Darwin
import Foundation
import ProcessKit
import VoiceBank

/// Перенос встреч и людей из архива заметок (Obsidian) в библиотеку.
///
/// - Заметка записи рекордера (`s3_recording_id`) ложится в каталог этой записи: если звук на месте,
///   встреча получает расшифровку, иначе появляется встреча только с текстом.
/// - Заметка Plaud становится отдельной встречей с пометкой «Plaud»; из нескольких вариантов
///   расшифровки одного файла берётся основной (`transcript_role: main`).
/// - Карточки людей добавляют людей в банк по имени и псевдонимам, без голоса; текст карточки уходит в заметки.
/// - Готовая расшифровка в каталоге не перезаписывается: повторный перенос ничего не портит.
public struct NotesImporter {
    public struct Report: Equatable {
        public var created: [String] = []
        public var withAudio: [String] = []
        public var skippedExisting: [String] = []
        public var skippedVariants = 0
        public var skippedUnknown: [String] = []
        public var peopleAdded = 0
        public var peopleKnown = 0
        public var failed: [String] = []
    }

    public static let peopleFolder = "Люди"
    /// Папки, которые не переносятся никогда, даже если оказались в архиве.
    public static let excludedFolders: Set<String> = ["personal", "hr", "Reels"]
    public static let service = "Архив заметок"

    private let root: URL
    private let recordings: URL
    private let otherFolders: [URL]
    private let ownerNames: [String]
    private let dryRun: Bool
    private let now: Date

    public init(root: URL, recordings: URL, otherFolders: [URL] = [], ownerNames: [String], dryRun: Bool = false,
                now: Date = Date()) {
        self.root = root
        self.recordings = recordings
        self.otherFolders = otherFolders
        self.ownerNames = ownerNames.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        self.dryRun = dryRun
        self.now = now
    }

    public func run(vault: URL) throws -> Report {
        var report = Report()
        let bank = VoiceBank(root: root)
        let files = PeopleFiles(root: root, recordingFolders: [recordings] + otherFolders)
        let notes = try meetingNotes(in: vault)

        // Сначала люди: по ним встречи узнают своих участников.
        var links: [String: Set<String>] = [:]
        for note in notes { for (file, shown) in note.1.personLinks { links[file, default: []].formUnion(shown) } }
        // Короткое имя владельца в чужой карточке не должно забирать его реплики.
        let ownerFirstNames = Set(ownerNames.compactMap { $0.split(separator: " ").first.map { Self.key(String($0)) } })
        var cardNotes: [String: String] = [:]
        let cards = try peopleCards(in: vault)
        // Имя, которым в заметках называли нескольких людей («Саша», «Лена»), псевдонимом не становится.
        var usage: [String: Set<String>] = [:]
        for card in cards {
            for alias in (links[card.file] ?? []).union([card.file, card.name]) { usage[Self.key(alias), default: []].insert(card.file) }
        }
        for card in cards {
            let aliases = Array((links[card.file] ?? []).union([card.file]).filter {
                Self.key($0) != Self.key(card.name) && (usage[Self.key($0)]?.count ?? 0) == 1 && $0.count > 2
                    && !ownerFirstNames.contains(Self.key($0))
            }).sorted()
            if isOwner(card.name) || aliases.contains(where: isOwner) { continue }
            if dryRun {
                if (try bank.findPerson(name: card.name)) != nil { report.peopleKnown += 1 } else { report.peopleAdded += 1 }
                continue
            }
            let person = try bank.ensurePerson(name: card.name, aliases: aliases, matchAliases: false)
            if person.created { report.peopleAdded += 1 } else { report.peopleKnown += 1 }
            if !card.body.isEmpty { cardNotes[person.personId] = card.body }
        }

        var chosen: [String: (URL, VaultNote)] = [:]
        for (url, note) in notes {
            guard let id = targetId(note) else { report.skippedUnknown.append(url.lastPathComponent); continue }
            if let role = note.role, role != "main" { report.skippedVariants += 1; continue }
            if chosen[id] != nil { report.skippedVariants += 1; continue }
            chosen[id] = (url, note)
        }

        var meetings: [String: [String]] = [:]
        for id in chosen.keys.sorted() {
            let (url, note) = chosen[id]!
            let existing = ([recordings] + otherFolders).map { $0.appendingPathComponent(id, isDirectory: true) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
            let directory = existing ?? recordings.appendingPathComponent(id, isDirectory: true)
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("transcript.json").path) {
                report.skippedExisting.append(id)
                continue
            }
            let hasAudio = FileManager.default.fileExists(atPath: directory.appendingPathComponent("system.m4a").path)
            if dryRun {
                report.created.append(id)
                if hasAudio { report.withAudio.append(id) }
                continue
            }
            do {
                let people = try write(note, source: url, id: id, to: directory, isNew: existing == nil, bank: bank)
                for person in people { meetings[person, default: []].append(id) }
                report.created.append(id)
                if hasAudio { report.withAudio.append(id) }
            } catch {
                report.failed.append(id)
            }
        }

        guard !dryRun else { return report }
        try files.addImportedMeetings(meetings)
        try files.sync()
        for (person, body) in cardNotes {
            try files.appendNotes("### Из архива встреч\n\n" + body, personId: person)
        }
        return report
    }

    // MARK: Встреча

    /// Пишет файлы встречи. Возвращает ID людей из банка, узнанных среди говорящих.
    private func write(_ note: VaultNote, source: URL, id: String, to directory: URL, isNew: Bool,
                       bank: VoiceBank) throws -> [String] {
        let fm = FileManager.default
        if isNew { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        let started = startDate(note) ?? Self.date(fromId: id) ?? now
        let isPlaud = note.recordingId == nil

        if isNew {
            var meta: [String: Any] = [
                "recording_id": id,
                "started_at": Self.iso(started),
                "app": isPlaud ? "plaud" : (note.fields["app"] ?? "manual"),
                "app_name": isPlaud ? "Plaud" : (note.fields["app_name"] ?? "Архив заметок"),
            ]
            if let duration = note.durationSec { meta["duration_sec"] = duration }
            if let title = note.title { meta["window_title"] = title }
            try Self.writeFile(try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]),
                               to: directory.appendingPathComponent("meta.json"))
        }

        let (transcript, people) = try self.transcript(note, bank: bank)
        let json = try ProcessingJSON.encode(transcript)
        try Self.writeFile(json, to: directory.appendingPathComponent("transcript.json"))
        try Self.writeFile(Data(TranscriptBuilder.markdown(transcript).utf8), to: directory.appendingPathComponent("transcript.md"))
        try Self.writeFile(try Data(contentsOf: source), to: directory.appendingPathComponent("source-note.md"))

        if let summary = summary(note) {
            let file: [String: Any] = ["schema": 1, "results": [[
                "template": "summary", "service": Self.service, "created_at": Self.iso(now),
                "transcript_sha256": SHA256.hash(data: json).map { String(format: "%02x", $0) }.joined(),
                "text": summary,
            ]]]
            try Self.writeFile(try JSONSerialization.data(withJSONObject: file, options: [.prettyPrinted, .sortedKeys]),
                               to: directory.appendingPathComponent("analysis.json"))
        }
        var marker: [String: Any] = ["schema": 1, "source": isPlaud ? "plaud" : "s3-recorder",
                                     "note": source.lastPathComponent, "imported_at": Self.iso(now)]
        if let title = note.title { marker["title"] = title }
        if let plaud = note.plaudFileId { marker["plaud_file_id"] = plaud }
        // Последним: по нему запись считается перенесённой (и её расшифровка уходит в S3).
        try Self.writeFile(try JSONSerialization.data(withJSONObject: marker, options: [.prettyPrinted, .sortedKeys]),
                           to: directory.appendingPathComponent("import.json"))
        return people
    }

    func transcript(_ note: VaultNote, bank: VoiceBank) throws -> (Transcript, [String]) {
        var labels: [String: String] = [:]
        var owners = Set(ownerNames.map(Self.key))
        for p in note.participants {
            if let label = p.label { labels[Self.key(label)] = p.name }
            if p.isOwner { owners.insert(Self.key(p.name)); if let l = p.label { owners.insert(Self.key(l)) } }
        }
        let lines = note.lines.map { line -> VaultNote.Line in
            var copy = line
            if let name = labels[Self.key(line.speaker)] { copy.speaker = name } else { copy.speaker = Self.cleanSpeaker(line.speaker) }
            if let name = labels[Self.key(copy.speaker)] { copy.speaker = name }
            return copy
        }
        // Люди банка по имени и псевдонимам: разные написания одного человека — один говорящий.
        var known: [String: (id: String, name: String)] = [:]
        for person in try bank.list() {
            for name in [person.name] + person.aliases { known[Self.key(name)] = known[Self.key(name)] ?? (person.personId, person.name) }
        }
        let total = note.durationSec ?? 0
        var segments: [TranscriptSegment] = []
        var speakerIds: [String: String] = [:], names: [String: String] = [:], personIds: [String: String] = [:]
        var order: [String] = []
        var ownerName: String?
        for (index, line) in lines.enumerated() {
            let isOwner = owners.contains(Self.key(line.speaker))
            let next = lines[(index + 1)...].first { $0.start > line.start }?.start
            var end = next ?? max(line.start + 1, min(total, line.start + Double(line.text.count) / 12))
            if end <= line.start { end = line.start + 1 }
            let person = Self.isPlaceholder(line.speaker) ? nil : known[Self.key(line.speaker)]
            let identity = person.map { "id:" + $0.id } ?? Self.key(line.speaker)
            let speaker: String
            if isOwner {
                speaker = "owner"
                ownerName = ownerName ?? line.speaker
            } else if let existing = speakerIds[identity] {
                speaker = existing
            } else {
                speaker = "s\(speakerIds.count + 1)"
                speakerIds[identity] = speaker
                names[speaker] = person?.name ?? line.speaker
                if let person { personIds[speaker] = person.id }
                order.append(speaker)
            }
            segments.append(TranscriptSegment(id: "n-\(index + 1)", start: line.start, end: end,
                                              track: isOwner ? .mic : .system, speakerId: speaker, text: line.text))
        }
        segments.sort { ($0.startSec, $0.track == .mic ? 0 : 1) < ($1.startSec, $1.track == .mic ? 0 : 1) }

        func intervals(_ id: String) -> [SpeechInterval] {
            var merged: [SpeechInterval] = []
            for s in segments.filter({ $0.speakerId == id }).sorted(by: { $0.startSec < $1.startSec }) {
                if let last = merged.last, s.startSec <= last.endSec {
                    merged[merged.count - 1].endSec = max(last.endSec, s.endSec)
                } else { merged.append(SpeechInterval(s.startSec, s.endSec)) }
            }
            return merged
        }
        var speakers: [TranscriptSpeaker] = []
        if segments.contains(where: { $0.speakerId == "owner" }) {
            speakers.append(TranscriptSpeaker(id: "owner", track: .mic, name: ownerNames.first ?? ownerName,
                                              source: .owner, intervals: intervals("owner")))
        }
        var people: [String] = []
        for id in order {
            let name = names[id]!
            let unknown = Self.isPlaceholder(name)
            let person = personIds[id]
            if let person { people.append(person) }
            speakers.append(TranscriptSpeaker(id: id, track: .system, name: unknown ? nil : name,
                                              source: unknown ? nil : .manual, personId: person, intervals: intervals(id)))
        }
        return (Transcript(language: "ru", segments: segments, speakers: speakers), Array(Set(people)).sorted())
    }

    /// Резюме встречи: разделы «Summary», «Решения» и «Action points» заметки.
    func summary(_ note: VaultNote) -> String? {
        let parts: [(String, String)] = [("Резюме", "Summary"), ("Решения и договорённости", "Решения"), ("Задачи", "Action points")]
        let blocks = parts.compactMap { title, prefix -> String? in
            guard let body = note.section(prefix).map(VaultNote.plain)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !body.isEmpty else { return nil }
            let cleaned = body.replacingOccurrences(of: #"\s*\^t[\w-]+"#, with: "", options: .regularExpression)
            return "## \(title)\n\n\(cleaned)"
        }
        return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
    }

    // MARK: Каталоги и ID

    func targetId(_ note: VaultNote) -> String? {
        if let id = note.recordingId { return Self.isMeetingId(id) ? id : nil }
        guard let plaud = note.plaudFileId, let started = startDate(note) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyyMMdd-HHmmss"
        let digest = SHA256.hash(data: Data(plaud.utf8))
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let suffix = String(digest.prefix(4).map { alphabet[Int($0) % alphabet.count] })
        return f.string(from: started) + "-" + suffix
    }

    /// `date: 2026-12-16 13:29` — местное время.
    func startDate(_ note: VaultNote) -> Date? {
        guard let raw = note.fields["date"] else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            f.dateFormat = format
            if let date = f.date(from: raw) { return date }
        }
        return nil
    }

    private func meetingNotes(in vault: URL) throws -> [(URL, VaultNote)] {
        var result: [(URL, VaultNote)] = []
        let folders = try FileManager.default.contentsOfDirectory(at: vault, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .filter { !Self.excludedFolders.contains($0.lastPathComponent) && $0.lastPathComponent != Self.peopleFolder
                && !$0.lastPathComponent.hasPrefix(".") && !$0.lastPathComponent.hasPrefix("_") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for folder in folders {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".md") && !$0.hasPrefix("_") }.sorted()
            for name in names {
                let url = folder.appendingPathComponent(name)
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                result.append((url, VaultNote(text: text)))
            }
        }
        return result
    }

    struct Card { var file: String; var name: String; var body: String }

    func peopleCards(in vault: URL) throws -> [Card] {
        let folder = vault.appendingPathComponent(Self.peopleFolder, isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".md") && !$0.hasPrefix("_") && !$0.hasPrefix(".") }.sorted()
        return names.compactMap { name in
            guard let text = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) else { return nil }
            let note = VaultNote(text: text)
            let file = String(name.dropLast(3))
            let person = note.fields["plaud_person"] ?? file
            guard !Self.isPlaceholder(person) else { return nil }
            let body = note.sections
                .filter { !$0.body.isEmpty }
                .map { "#### \($0.title)\n\n" + VaultNote.plain($0.body) }
                .joined(separator: "\n\n")
            return Card(file: file, name: person, body: body)
        }
    }

    // MARK: Вспомогательное

    private func isOwner(_ name: String) -> Bool { ownerNames.map(Self.key).contains(Self.key(name)) }

    static func key(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
            .replacingOccurrences(of: "ё", with: "е")
    }

    /// «Никита (Speaker 3)» → «Никита», «Кирилл (A·1)» → «Кирилл»: метка диаризации в скобках не часть имени.
    static func cleanSpeaker(_ name: String) -> String {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "("), open > name.startIndex else { return name }
        let inner = String(name[name.index(after: open)..<name.index(before: name.endIndex)])
        let base = name[..<open].trimmingCharacters(in: .whitespaces)
        return isPlaceholder(inner) && !base.isEmpty ? base : name
    }

    /// «Спикер 3», «Speaker 1», «A·1», «Не определено», «Неизвестный» — не имя человека.
    static func isPlaceholder(_ name: String) -> Bool {
        let k = key(name)
        if k.range(of: #"^\S·\d+$"#, options: .regularExpression) != nil { return true }
        if k.isEmpty || k.hasPrefix("не определ") || k.hasPrefix("неизвест") || k == "unknown" { return true }
        for prefix in ["спикер", "speaker", "собеседник"] where k.hasPrefix(prefix) {
            return k.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces).allSatisfy(\.isNumber)
        }
        return false
    }

    static func isMeetingId(_ s: String) -> Bool {
        let p = Array(s.utf8)
        guard p.count == 20, p[8] == 0x2d, p[15] == 0x2d else { return false }
        for (i, c) in p.enumerated() where i != 8 && i != 15 {
            let digit = (0x30...0x39).contains(c)
            if i < 15 ? !digit : !(digit || (0x61...0x7a).contains(c)) { return false }
        }
        return true
    }

    static func date(fromId id: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.date(from: String(id.prefix(15)))
    }

    static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    /// Файл 0600, атомарная замена.
    static func writeFile(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".import-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        close(fd)
        do {
            try data.write(to: temporary)
            guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch { unlink(temporary.path); throw error }
    }
}
