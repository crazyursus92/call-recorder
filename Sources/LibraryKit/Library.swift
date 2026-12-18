import Foundation
import MeetingSearch

/// Папки записей так же, как в основном приложении (см. CONTRACT.md «Каталоги на диске»).
public struct LibraryFolders: Equatable, Sendable {
    public var current: URL
    public var previous: URL?
    public var all: [(URL, FolderKind)] { [(current, .current)] + (previous.map { [($0, .previous)] } ?? []) }

    public static func == (l: Self, r: Self) -> Bool { l.current == r.current && l.previous == r.previous }

    public static func resolve(defaults: UserDefaults = .standard, root: URL = ModelStore.dataRoot,
                               homeOverridden: Bool = LibraryFolders.homeOverridden) -> LibraryFolders {
        let fallback = root.appendingPathComponent("recordings", isDirectory: true).standardizedFileURL
        guard !homeOverridden else { return .init(current: fallback, previous: nil) }
        func url(_ key: String) -> URL? {
            let raw = (defaults.string(forKey: key) ?? "").trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else { return nil }
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        }
        let current = url("recordingsFolder") ?? fallback
        let previous = url("recordingsFolderPrevious").flatMap { $0.path == current.path ? nil : $0 }
        return .init(current: current, previous: previous)
    }

    public static var homeOverridden: Bool {
        guard let raw = getenv("CALLRECORDER_HOME") else { return false }
        return raw.pointee != 0
    }
}

public enum MeetingScanner {
    /// Список записей из всех папок, новые сверху. Чтение параллельное, вызывать не с главного потока.
    public static func scan(_ folders: LibraryFolders, now: Date = Date()) -> [MeetingSummary] {
        var jobs: [(URL, FolderKind)] = []
        for (folder, kind) in folders.all {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where MeetingID.isValid(name) {
                jobs.append((folder.appendingPathComponent(name, isDirectory: true), kind))
            }
        }
        let lock = NSLock()
        var out: [MeetingSummary?] = Array(repeating: nil, count: jobs.count)
        let chunk = max(1, jobs.count / (ProcessInfo.processInfo.activeProcessorCount * 2))
        let chunks = (jobs.count + chunk - 1) / chunk
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
            let formatter = ISO8601DateFormatter()
            var local: [(Int, MeetingSummary)] = []
            for i in (c * chunk)..<min(jobs.count, (c + 1) * chunk) {
                if let m = MeetingLoader.load(jobs[i].0, folder: jobs[i].1, now: now, formatter: formatter) { local.append((i, m)) }
            }
            lock.lock(); for (i, m) in local { out[i] = m }; lock.unlock()
        }
        var seen = Set<String>()
        return out.compactMap { $0 }
            .sorted { $0.startedAt != $1.startedAt ? $0.startedAt > $1.startedAt : $0.id > $1.id }
            .filter { seen.insert($0.id).inserted }   // одна запись в двух папках — показываем текущую
    }
}

/// Связанные части одной разделённой встречи.
public enum SplitChain {
    /// Части цепочки по порядку, включая саму запись. Ссылки на отсутствующие записи пропускаются.
    public static func parts(of id: String, in meetings: [MeetingSummary]) -> [MeetingSummary] {
        let byID = Dictionary(meetings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard byID[id] != nil else { return [] }
        var head = id, guardCount = 0
        while let prev = byID[head]?.split?.previousID, byID[prev] != nil, guardCount < 1000 { head = prev; guardCount += 1 }
        var chain: [MeetingSummary] = []
        var cursor: String? = head
        var visited = Set<String>()
        while let c = cursor, let m = byID[c], visited.insert(c).inserted {
            chain.append(m)
            cursor = m.split?.nextID
        }
        return chain
    }
}

public struct MeetingFilter: Equatable, Sendable {
    public var query = ""
    public var appBundle: String?
    /// Только встречи, где есть этот человек из банка голосов.
    public var personID: String?
    public init(query: String = "", appBundle: String? = nil, personID: String? = nil) {
        self.query = query; self.appBundle = appBundle; self.personID = personID
    }
}

public enum MeetingFiltering {
    /// Фильтр по приложению и запросу. `textMatches` — id записей, где запрос найден в расшифровке.
    public static func apply(_ meetings: [MeetingSummary], filter: MeetingFilter, textMatches: Set<String>,
                             personMatches: Set<String> = []) -> [MeetingSummary] {
        let terms = SearchText.terms(filter.query)
        return meetings.filter { m in
            if let app = filter.appBundle, m.appBundle != app { return false }
            if filter.personID != nil, !personMatches.contains(m.id) { return false }
            if terms.isEmpty { return true }
            let head = SearchText.fold(m.title + " " + m.appName)
            return terms.allSatisfy { head.contains($0) } || textMatches.contains(m.id)
        }
    }

    public static func apps(_ meetings: [MeetingSummary]) -> [(bundle: String, name: String)] {
        var seen: [String: String] = [:]
        for m in meetings where seen[m.appBundle] == nil { seen[m.appBundle] = m.appName }
        return seen.map { ($0.key, $0.value) }.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }
}

public enum SearchText {
    public static func fold(_ s: String) -> String { SearchFold.fold(s) }
    public static func terms(_ q: String) -> [String] { SearchFold.terms(q) }
}

/// Текст расшифровок для поиска: читается в фоне, кешируется по (размер, время изменения).
public final class TranscriptTextIndex: @unchecked Sendable {
    private struct Entry { var stamp: String; var text: String; var participants: [Participant] }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    public init() {}

    public static func stamp(_ url: URL) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return "\(a[.size] ?? 0)-\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }

    /// Обновляет записи индекса для переданных встреч; возвращает, сколько файлов прочитано заново.
    @discardableResult
    public func update(_ meetings: [MeetingSummary], cancelled: () -> Bool = { false }) -> Int {
        var read = 0
        let present = Set(meetings.map(\.id))
        lock.lock(); entries = entries.filter { present.contains($0.key) }; lock.unlock()
        for m in meetings where m.hasTranscript {
            if cancelled() { break }
            let url = m.directory.appendingPathComponent("transcript.json")
            guard let transcriptStamp = Self.stamp(url) else { continue }
            // Итоги разбора тоже ищутся: их изменение обновляет запись индекса.
            let analysis = m.directory.appendingPathComponent(AnalysisTexts.fileName)
            let stamp = transcriptStamp + "|" + (Self.stamp(analysis) ?? "")
            lock.lock(); let cached = entries[m.id]?.stamp == stamp; lock.unlock()
            if cached { continue }
            let loaded = try? TranscriptLoader.load(url)
            let summaries = AnalysisTexts.load(m.directory).map(\.text)
            let text = SearchText.fold(((loaded?.segments.map(\.text) ?? []) + summaries).joined(separator: "\n"))
            lock.lock(); entries[m.id] = Entry(stamp: stamp, text: text, participants: loaded.map(TranscriptParticipants.names) ?? []); lock.unlock()
            read += 1
        }
        return read
    }

    public func matches(query: String) -> Set<String> {
        let terms = SearchText.terms(query)
        guard !terms.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        return Set(entries.filter { e in terms.allSatisfy { e.value.text.contains($0) } }.map(\.key))
    }

    /// Названные участники встреч (для строки списка и фильтра по человеку).
    public func participants() -> [String: [Participant]] {
        lock.lock(); defer { lock.unlock() }
        return entries.compactMapValues { $0.participants.isEmpty ? nil : $0.participants }
    }
}
