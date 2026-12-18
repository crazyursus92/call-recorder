import Foundation

// Поиск по встречам: общий для Библиотеки (LibraryKit) и локального API/MCP (APIKit).
// Только структуры и перечисления: модуль линкуется и в основной процесс, и в LibraryRuntime.

/// Откуда фрагмент: название, итоги разбора или расшифровка.
public enum SearchSource: String, Codable, Sendable, CaseIterable {
    case title, summary, transcript
}

public struct SearchSnippet: Codable, Equatable, Sendable {
    public var source: SearchSource
    public var text: String
    public init(source: SearchSource, text: String) { self.source = source; self.text = text }
}

public enum SearchFold {
    public static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
    }
    public static func terms(_ q: String) -> [String] { fold(q).split(whereSeparator: \.isWhitespace).map(String.init) }
}

/// Тексты одной встречи для поиска.
public struct MeetingDocument: Sendable {
    public var title: String
    /// Итоги разбора (резюме, задачи, договорённости), по одному тексту на шаблон.
    public var summaries: [String]
    public var transcript: String

    public init(title: String, summaries: [String], transcript: String) {
        self.title = title
        self.summaries = summaries
        self.transcript = transcript
    }

    /// Всё вместе, свёрнутое для поиска (регистр и диакритика не важны).
    public var foldedText: String {
        SearchFold.fold(([title] + summaries + [transcript]).joined(separator: "\n"))
    }
}

public enum MeetingSearch {
    public static let snippetLength = 240

    /// Встреча подходит, если в её текстах есть все слова запроса.
    public static func matches(folded: String, terms: [String]) -> Bool {
        !terms.isEmpty && terms.allSatisfy { folded.contains($0) }
    }

    /// Фрагменты со словами запроса: сначала название и итоги, потом строки расшифровки,
    /// внутри источника — где больше разных слов запроса. Пусто, если встреча не подходит.
    public static func snippets(_ document: MeetingDocument, query: String, limit: Int = 5) -> [SearchSnippet] {
        let terms = SearchFold.terms(query)
        guard matches(folded: document.foldedText, terms: terms), limit > 0 else { return [] }
        var found: [(source: SearchSource, score: Int, order: Int, text: String)] = []
        var order = 0
        func scan(_ text: String, _ source: SearchSource) {
            for line in text.split(whereSeparator: \.isNewline) {
                let raw = line.trimmingCharacters(in: .whitespaces)
                guard !raw.isEmpty else { continue }
                let folded = SearchFold.fold(raw)
                let score = terms.filter { folded.contains($0) }.count
                if score > 0 { found.append((source, score, order, excerpt(raw, folded: folded, terms: terms))) }
                order += 1
            }
        }
        scan(document.title, .title)
        document.summaries.forEach { scan($0, .summary) }
        scan(document.transcript, .transcript)
        let rank: (SearchSource) -> Int = { SearchSource.allCases.firstIndex(of: $0)! }
        return found
            .sorted { ($0.score, -rank($0.source), -$0.order) > ($1.score, -rank($1.source), -$1.order) }
            .prefix(limit)
            .map { SearchSnippet(source: $0.source, text: $0.text) }
    }

    /// Кусок строки вокруг первого найденного слова, не длиннее `snippetLength`.
    static func excerpt(_ line: String, folded: String, terms: [String]) -> String {
        guard line.count > snippetLength else { return line }
        // fold сохраняет число символов для кириллицы и латиницы; при расхождении берём начало строки.
        let offset = folded.count == line.count
            ? terms.compactMap { folded.range(of: $0).map { folded.distance(from: folded.startIndex, to: $0.lowerBound) } }.min() ?? 0
            : 0
        let start = max(0, min(offset - snippetLength / 3, line.count - snippetLength))
        let from = line.index(line.startIndex, offsetBy: start)
        let to = line.index(from, offsetBy: snippetLength)
        return (start > 0 ? "…" : "") + line[from..<to].trimmingCharacters(in: .whitespaces) + (to < line.endIndex ? "…" : "")
    }
}

/// Итоги разбора из `analysis.json` (формат AnalysisKit, schema 1) без зависимости от AnalysisKit.
public enum AnalysisTexts {
    public struct Result: Codable, Equatable, Sendable {
        public var template: String
        public var text: String
        public var createdAt: String?
        enum CodingKeys: String, CodingKey { case template, text, createdAt = "created_at" }
    }
    private struct File: Decodable { var schema: Int; var results: [Result] }

    public static let fileName = "analysis.json"

    public static func decode(_ data: Data) -> [Result] {
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.schema == 1 else { return [] }
        return file.results.filter { !$0.text.isEmpty }
    }

    public static func load(_ directory: URL) -> [Result] {
        (try? Data(contentsOf: directory.appendingPathComponent(fileName))).map(decode) ?? []
    }
}
