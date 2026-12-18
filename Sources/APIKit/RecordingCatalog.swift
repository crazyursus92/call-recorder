import Foundation
import MeetingSearch

struct RecordingCatalog {
    static let files = ["mic.m4a", "system.m4a", "meta.json", "transcript.json", "transcript.md"]

    struct Recording: Encodable {
        struct File: Encodable { let name: String; let size: Int64 }

        let id: String
        let title: String?
        let appName: String
        let startedAt: String
        let endedAt: String
        let durationSec: Int
        let manual: Bool?
        let files: [File]
        let hasTranscript: Bool
        let uploaded: Bool

        enum CodingKeys: String, CodingKey {
            case id, title, manual, files, uploaded
            case appName = "app_name", startedAt = "started_at", endedAt = "ended_at"
            case durationSec = "duration_sec", hasTranscript = "has_transcript"
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(id, forKey: .id)
            try values.encode(title, forKey: .title)
            try values.encode(appName, forKey: .appName)
            try values.encode(startedAt, forKey: .startedAt)
            try values.encode(endedAt, forKey: .endedAt)
            try values.encode(durationSec, forKey: .durationSec)
            try values.encodeIfPresent(manual, forKey: .manual)
            try values.encode(files, forKey: .files)
            try values.encode(hasTranscript, forKey: .hasTranscript)
            try values.encode(uploaded, forKey: .uploaded)
        }
    }

    struct Page: Encodable {
        let recordings: [Recording]
        let nextBefore: String?

        enum CodingKeys: String, CodingKey { case recordings, nextBefore = "next_before" }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(recordings, forKey: .recordings)
            try values.encode(nextBefore, forKey: .nextBefore)
        }
    }

    private struct Meta: Decodable {
        let recordingId: String
        let windowTitle: String?
        let appName: String
        let app: String
        let startedAt: String
        let endedAt: String
        let durationSec: Int
    }

    /// Название, заданное человеком в Библиотеке (`title.json`); важнее названия окна из `meta.json`.
    private struct OwnTitle: Decodable {
        let schema: Int
        let title: String
    }

    private struct Capture: Decodable {
        let status: String
        let startedAt: String
        let endedAt: String
    }

    private struct Finalized {
        let directory: Directory
        let mic: LocalFile
        let system: LocalFile
        let start: Date
        let end: Date
    }

    private let roots: [Directory]
    private let current: String?
    private let decoder = JSONDecoder()
    private let dates = RecordingDates()

    init(folders: [URL], current: String?) {
        roots = folders.compactMap { try? Directory($0) }
        self.current = current
        decoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    static func validID(_ id: String) -> Bool {
        let parts = id.utf8.split(separator: 45, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 8, parts[1].count == 6, parts[2].count == 4 else { return false }
        let digits: (UInt8) -> Bool = { (48...57).contains($0) }
        return parts[0].allSatisfy(digits) && parts[1].allSatisfy(digits)
            && parts[2].allSatisfy { digits($0) || (97...122).contains($0) }
    }

    func page(limit: Int, before: String?, query: String?) -> Page {
        var candidates: [String: [Directory]] = [:]
        for root in roots {
            for id in root.names() where Self.validID(id) && id != current && (before.map { id < $0 } ?? true) {
                candidates[id, default: []].append(root)
            }
        }
        let search = query.flatMap { $0.isEmpty ? nil : $0 }
        var records: [Recording] = []
        // Время закодировано в ID. До чтения метаданных отсекаем предыдущие страницы.
        for id in candidates.keys.sorted(by: >) {
            if Task.isCancelled { break }
            guard let roots = candidates[id], let finalized = finalized(id, in: roots) else { continue }
            if records.count == limit, search == nil { return Page(recordings: records, nextBefore: records.last?.id) }
            guard let record = recording(id, finalized, query: search) else { continue }
            if records.count == limit { return Page(recordings: records, nextBefore: records.last?.id) }
            records.append(record)
        }
        return Page(recordings: records, nextBefore: nil)
    }

    struct SearchHit: Encodable {
        let recording: Recording
        let snippets: [SearchSnippet]
    }

    struct SearchPage: Encodable {
        let results: [SearchHit]
        /// Подходящих встреч больше, чем `limit`: стоит сузить запрос или период.
        let truncated: Bool
    }

    /// День в формате YYYY-MM-DD → yyyyMMdd (как в начале id записи).
    static func day(_ value: String) -> String? {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
        return parts.joined()
    }

    /// Поиск по названиям, итогам разбора и расшифровкам, новые встречи сверху.
    /// `since`/`until` — дни yyyyMMdd включительно (по дате начала записи).
    func search(query: String, since: String?, until: String?, limit: Int) -> SearchPage {
        var ids = Set<String>()
        for root in roots {
            for id in root.names() where Self.validID(id) && id != current {
                let day = String(id.prefix(8))
                if let since, day < since { continue }
                if let until, day > until { continue }
                ids.insert(id)
            }
        }
        var hits: [SearchHit] = []
        for id in ids.sorted(by: >) {
            if Task.isCancelled { break }
            guard let finalized = finalized(id, in: roots), let record = recording(id, finalized, query: nil) else { continue }
            let dir = finalized.directory
            let transcript = (try? LocalFile(in: dir, name: "transcript.md").contents(upTo: 16 * 1024 * 1024))
                .flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let summaries = (try? LocalFile(in: dir, name: AnalysisTexts.fileName).contents(upTo: 4 * 1024 * 1024))
                .map(AnalysisTexts.decode)?.map(\.text) ?? []
            let document = MeetingDocument(title: record.title ?? "", summaries: summaries, transcript: transcript)
            let snippets = MeetingSearch.snippets(document, query: query)
            guard !snippets.isEmpty else { continue }
            if hits.count == limit { return SearchPage(results: hits, truncated: true) }
            hits.append(SearchHit(recording: record, snippets: snippets))
        }
        return SearchPage(results: hits, truncated: false)
    }

    /// Итоги разбора одной встречи (`analysis.json`); пусто, если её не разбирали.
    func analysis(_ id: String) throws -> [AnalysisTexts.Result] {
        guard id != current else { throw HTTPError.conflict }
        guard let finalized = finalized(id, in: roots) else { throw HTTPError.notFound }
        guard let data = try? LocalFile(in: finalized.directory, name: AnalysisTexts.fileName).contents(upTo: 4 * 1024 * 1024) else { return [] }
        return AnalysisTexts.decode(data)
    }

    func recording(_ id: String) -> Recording? {
        guard id != current, let finalized = finalized(id, in: roots) else { return nil }
        return recording(id, finalized, query: nil)
    }

    func file(_ name: String, id: String) throws -> LocalFile {
        guard Self.files.contains(name) else { throw HTTPError.notFound }
        guard id != current else { throw HTTPError.conflict }
        guard let finalized = finalized(id, in: roots) else { throw HTTPError.notFound }
        switch name {
        case "mic.m4a": return finalized.mic
        case "system.m4a": return finalized.system
        default:
            guard let file = try? LocalFile(in: finalized.directory, name: name) else { throw HTTPError.notFound }
            return file
        }
    }

    private func finalized(_ id: String, in roots: [Directory]) -> Finalized? {
        guard Self.validID(id) else { return nil }
        for root in roots {
            guard let dir = try? Directory(in: root, name: id),
                  let mic = try? LocalFile(in: dir, name: "mic.m4a"),
                  let system = try? LocalFile(in: dir, name: "system.m4a"),
                  let capture: Capture = decode("capture.json", in: dir),
                  capture.status == "finalized",
                  let start = dates.date(capture.startedAt), let end = dates.date(capture.endedAt) else { continue }
            return Finalized(directory: dir, mic: mic, system: system, start: start, end: end)
        }
        return nil
    }

    private func recording(_ id: String, _ recording: Finalized, query: String?) -> Recording? {
        let directory = recording.directory
        let decoded: Meta? = decode("meta.json", in: directory)
        let meta = decoded?.recordingId == id ? decoded : nil
        let own: OwnTitle? = decode("title.json", in: directory)
        let ownTitle = own.flatMap { $0.schema == 1 ? $0.title.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
        let title = ownTitle?.isEmpty == false ? ownTitle : meta?.windowTitle
        let appName = meta?.appName ?? "Неизвестно"
        if let query, title?.localizedCaseInsensitiveContains(query) != true,
           !appName.localizedCaseInsensitiveContains(query) { return nil }

        var files: [Recording.File] = [
            .init(name: "mic.m4a", size: recording.mic.size),
            .init(name: "system.m4a", size: recording.system.size)
        ]
        for name in Self.files.dropFirst(2) {
            if let file = try? LocalFile(in: directory, name: name) {
                files.append(.init(name: name, size: file.size))
            }
        }
        let uploaded = (try? LocalFile(in: directory, name: "upload.json").contents(upTo: 1024 * 1024))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["uploaded_at"]
        let start = meta.flatMap { dates.date($0.startedAt) } ?? recording.start
        let end = meta.flatMap { dates.date($0.endedAt) } ?? recording.end
        return Recording(id: id, title: title, appName: appName, startedAt: dates.utc(start), endedAt: dates.utc(end),
                         durationSec: meta?.durationSec ?? Int(end.timeIntervalSince(start).rounded()),
                         manual: meta?.app == "manual" ? true : nil, files: files,
                         hasTranscript: files.contains { $0.name.hasPrefix("transcript.") },
                         uploaded: uploaded != nil && !(uploaded is NSNull))
    }

    private func decode<T: Decodable>(_ name: String, in directory: Directory) -> T? {
        guard let data = try? LocalFile(in: directory, name: name).contents(upTo: 1024 * 1024) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }
}

struct RecordingDates {
    private let iso = ISO8601DateFormatter()
    private let fractionalISO = ISO8601DateFormatter()

    init() { fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }

    func date(_ value: String) -> Date? { fractionalISO.date(from: value) ?? iso.date(from: value) }
    func utc(_ value: Date) -> String {
        let seconds = value.timeIntervalSince1970
        return seconds.rounded(.towardZero) == seconds ? iso.string(from: value) : fractionalISO.string(from: value)
    }
}
