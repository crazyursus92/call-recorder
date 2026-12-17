import Foundation

/// Поиск по людям банка: имя и псевдонимы, без учёта регистра и «ё».
public enum PeopleSearch {
    public static func rank(_ people: [Person], query: String) -> [Person] {
        let terms = SearchText.terms(query)
        func order(_ a: Person, _ b: Person) -> Bool {
            a.recordingCount != b.recordingCount ? a.recordingCount > b.recordingCount
                : a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        guard !terms.isEmpty else { return people.sorted(by: order) }
        var scored: [(Person, Int)] = []
        for p in people {
            let names = [p.name] + p.aliases
            let folded = names.map(SearchText.fold)
            guard terms.allSatisfy({ t in folded.contains { $0.contains(t) } }) else { continue }
            // Лучше всего — имя или псевдоним начинается с запроса, потом совпадение внутри.
            let first = terms[0]
            let score = folded.contains { $0.hasPrefix(first) || $0.contains(" " + first) } ? 0 : 1
            scored.append((p, score))
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : order($0.0, $1.0) }.map(\.0)
    }
}

/// Защита от дубликатов: точное совпадение имени или псевдонима (регистр, «ё» и лишние пробелы не важны).
public enum NameCheck {
    public static func normalize(_ s: String) -> String { SearchText.fold(s).split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    public static func existing(named name: String, in people: [Person]) -> [Person] {
        let key = normalize(name)
        guard !key.isEmpty else { return [] }
        return people.filter { p in ([p.name] + p.aliases).contains { normalize($0) == key } }
    }

    public static func clean(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

/// Характерный фрагмент говорящего: самый длинный речевой интервал; если он длиннее `maxLength`, берётся середина.
public enum FragmentPicker {
    public static func pick(_ intervals: [TranscriptInterval], maxLength: Double = 8) -> TranscriptInterval? {
        let valid = intervals.filter { $0.end > $0.start && $0.start >= 0 && $0.start.isFinite && $0.end.isFinite }
        guard let longest = valid.min(by: { l, r in
            let a = l.end - l.start, b = r.end - r.start
            return a != b ? a > b : l.start < r.start
        }) else { return nil }
        let length = longest.end - longest.start
        guard length > maxLength else { return longest }
        let mid = (longest.start + longest.end) / 2
        return TranscriptInterval(start: mid - maxLength / 2, end: mid + maxLength / 2)
    }
}

/// Участник встречи: имя из расшифровки и, если назначен из банка, его ID.
public struct Participant: Equatable, Sendable {
    public var personID: String?
    public var name: String
}

public enum TranscriptParticipants {
    /// Названные собеседники по порядку первого интервала; владелец не входит.
    public static func names(of t: TranscriptData) -> [Participant] {
        var seen = Set<String>(), out: [Participant] = []
        let remote = t.speakers.filter { $0.track == "system" }.sorted {
            ($0.intervals.map(\.start).min() ?? .infinity, $0.id) < ($1.intervals.map(\.start).min() ?? .infinity, $1.id)
        }
        for s in remote {
            guard let n = TranscriptPresenter.nonEmpty(s.name) else { continue }
            let key = s.personID ?? "n:" + NameCheck.normalize(n)
            if seen.insert(key).inserted { out.append(Participant(personID: s.personID, name: n)) }
        }
        return out
    }
}

/// «Обновить другие встречи»: пачки до 100 каталогов и сводка хода.
public enum RefreshPlanner {
    public static func batches(_ dirs: [URL], size: Int = VoicesRequest.refreshBatch) -> [[URL]] {
        let n = max(1, min(size, VoicesRequest.refreshBatch))
        return stride(from: 0, to: dirs.count, by: n).map { Array(dirs[$0..<min($0 + n, dirs.count)]) }
    }

    /// Какие встречи имеет смысл пересчитывать: обработаны до конца и сейчас не в работе.
    public static func candidates(_ meetings: [MeetingSummary], excluding: Set<String> = []) -> [MeetingSummary] {
        meetings.filter { $0.hasTranscript && $0.status == .ready && !excluding.contains($0.id) }
    }
}

public struct RefreshTally: Equatable, Sendable {
    public var total: Int
    public var refreshed = 0
    public var busy: [String] = []                 // id записей, занятых другим процессом
    public var failed: [String: String] = [:]      // id → код ошибки
    public var batchFailure: String?               // вся пачка не прошла (например, таймаут)

    public init(total: Int) { self.total = total }
    public var processed: Int { refreshed + busy.count + failed.count }
    public var isComplete: Bool { processed >= total }
    public var fraction: Double { total == 0 ? 1 : min(1, Double(processed) / Double(total)) }

    public mutating func add(_ items: [RefreshItem]) {
        for i in items {
            let id = URL(fileURLWithPath: i.recordingDir).lastPathComponent
            switch i.errorCode {
            case nil: refreshed += 1
            case "busy"?: busy.append(id)
            case let c?: failed[id] = c
            }
        }
    }

    /// Пачка целиком не выполнена: её каталоги считаем неудачными, остальные пачки продолжаются.
    public mutating func addBatchFailure(_ dirs: [URL], failure: VoicesFailure) {
        for d in dirs { if failure.isBusy { busy.append(d.lastPathComponent) } else { failed[d.lastPathComponent] = failure.code } }
        batchFailure = failure.userText
    }
}
