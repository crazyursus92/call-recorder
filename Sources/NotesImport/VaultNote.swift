import Foundation

/// Заметка о встрече из архива Obsidian (сервер расшифровки): шапка YAML, разделы «## …», строки расшифровки.
public struct VaultNote: Equatable {
    public struct Line: Equatable {
        public var start: Double
        public var speaker: String
        public var text: String
    }
    public struct Participant: Equatable {
        public var name: String
        public var label: String?
        public var isOwner: Bool
    }

    public var fields: [String: String]
    public var lists: [String: [String]]
    public var sections: [(title: String, body: String)]
    public var lines: [Line]
    public var participants: [Participant]
    /// Wikilink-ссылки на карточки людей: имя файла карточки → показанное имя.
    public var personLinks: [String: Set<String>]

    public static func == (l: Self, r: Self) -> Bool {
        l.fields == r.fields && l.lists == r.lists && l.lines == r.lines && l.participants == r.participants
            && l.sections.map(\.title) == r.sections.map(\.title) && l.sections.map(\.body) == r.sections.map(\.body)
    }

    public var title: String? { fields["title"].flatMap { $0.isEmpty ? nil : $0 } }
    public var role: String? { fields["transcript_role"] }
    public var recordingId: String? { fields["s3_recording_id"] }
    public var plaudFileId: String? { fields["plaud_file_id"] }
    public var durationSec: Double? { fields["duration_sec"].flatMap(Double.init) }

    public func section(_ prefix: String) -> String? {
        sections.first { $0.title.hasPrefix(prefix) }?.body
    }

    // MARK: Разбор

    public init(text: String) {
        var fields: [String: String] = [:], lists: [String: [String]] = [:]
        var body = Substring(text)
        if text.hasPrefix("---\n"), let end = text.range(of: "\n---\n", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex) {
            var current: String?
            for raw in text[text.index(text.startIndex, offsetBy: 4)..<end.lowerBound].split(separator: "\n", omittingEmptySubsequences: false) {
                let line = String(raw)
                if line.hasPrefix("- "), let key = current {
                    lists[key, default: []].append(Self.scalar(String(line.dropFirst(2))))
                } else if let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "),
                          line[..<colon].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                    let key = String(line[..<colon])
                    let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    current = key
                    if !value.isEmpty, value != "null", value != "[]" { fields[key] = Self.scalar(value) }
                }
            }
            body = text[end.upperBound...]
        }
        self.fields = fields
        self.lists = lists

        var sections: [(String, String)] = []
        var title: String?, chunk: [Substring] = []
        func flush() {
            if let title { sections.append((title, chunk.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))) }
        }
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("## ") {
                flush()
                title = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                chunk = []
            } else { chunk.append(line) }
        }
        flush()
        self.sections = sections

        var links: [String: Set<String>] = [:]
        Self.collectLinks(String(body), into: &links)
        personLinks = links
        lines = (sections.first { $0.0.hasPrefix("Полная расшифровка") }?.1 ?? "")
            .split(separator: "\n").compactMap { Self.line(String($0)) }
        participants = (lists["participants"] ?? []).map(Self.participant)
    }

    /// `**[01:02] Имя:** текст ^t0001` и `**[1:02:03] …`.
    static func line(_ raw: String) -> Line? {
        guard raw.hasPrefix("**["), let close = raw.range(of: "] "),
              let nameEnd = raw.range(of: ":** ", range: close.upperBound..<raw.endIndex) ?? raw.range(of: ":**", range: close.upperBound..<raw.endIndex)
        else { return nil }
        let parts = raw[raw.index(raw.startIndex, offsetBy: 3)..<close.lowerBound].split(separator: ":").map { Double($0) }
        guard (2...3).contains(parts.count), parts.allSatisfy({ $0 != nil }) else { return nil }
        let start = parts.reduce(0.0) { $0 * 60 + $1! }
        let speaker = plain(String(raw[close.upperBound..<nameEnd.lowerBound])).trimmingCharacters(in: .whitespaces)
        var text = String(raw[nameEnd.upperBound...])
        if let anchor = text.range(of: #"\s\^t[\w-]+$"#, options: .regularExpression) { text.removeSubrange(anchor) }
        text = plain(text).trimmingCharacters(in: .whitespaces)
        guard !speaker.isEmpty, !text.isEmpty else { return nil }
        return Line(start: start, speaker: speaker, text: text)
    }

    /// `Имя Фамилия [Спикер 2] (роль)`.
    static func participant(_ raw: String) -> Participant {
        var name = plain(raw), label: String?, role = ""
        if let open = name.firstIndex(of: "("), name.hasSuffix(")") {
            role = String(name[open...])
            name = String(name[..<open]).trimmingCharacters(in: .whitespaces)
        }
        if let open = name.firstIndex(of: "["), let close = name.lastIndex(of: "]"), open < close {
            label = String(name[name.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
            name = String(name[..<open]).trimmingCharacters(in: .whitespaces)
        }
        return Participant(name: name, label: label?.isEmpty == false ? label : nil, isOwner: role.contains("владел"))
    }

    /// Убирает wikilink-разметку: `[[путь|Текст]]` → «Текст», `[[путь]]` → последнее звено пути.
    public static func plain(_ text: String) -> String {
        var result = "", rest = Substring(text)
        while let open = rest.range(of: "[["), let close = rest.range(of: "]]", range: open.upperBound..<rest.endIndex) {
            result += rest[..<open.lowerBound]
            let inner = rest[open.upperBound..<close.lowerBound].replacingOccurrences(of: "\\|", with: "|")
            if let bar = inner.lastIndex(of: "|") {
                result += inner[inner.index(after: bar)...]
            } else {
                let target = inner.split(separator: "#").first.map(String.init) ?? inner
                result += target.split(separator: "/").last.map(String.init) ?? target
            }
            rest = rest[close.upperBound...]
        }
        return result + rest
    }

    static func collectLinks(_ text: String, into links: inout [String: Set<String>]) {
        let pattern = ##"\[\[[^\]]*?Люди/([^\]|\\#]+)(?:\\?\|([^\]]+))?\]\]"##
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
        let ns = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let file = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            guard !file.hasPrefix("_") else { continue }
            var shown = file
            if match.range(at: 2).location != NSNotFound { shown = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces) }
            links[file, default: []].insert(shown)
        }
    }

    static func scalar(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
            return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\""),
           let data = value.data(using: .utf8), let decoded = try? JSONDecoder().decode(String.self, from: data) {
            return decoded
        }
        return value
    }
}
