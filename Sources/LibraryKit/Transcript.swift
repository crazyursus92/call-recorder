import Foundation

public struct TranscriptInterval: Equatable, Sendable { public var start: Double; public var end: Double }

public struct TranscriptSegmentData: Equatable, Sendable, Identifiable {
    public var id: String
    public var start: Double
    public var end: Double
    public var track: String          // "mic" | "system"
    public var speakerID: String?
    public var text: String
}

public struct TranscriptSpeakerData: Equatable, Sendable {
    public var id: String
    public var track: String
    public var name: String?
    public var source: String?        // screen | voice-bank | manual | owner | nil
    public var personID: String?      // человек из банка голосов
    public var confidence: Double?
    public var coverage: Double?
    public var intervals: [TranscriptInterval]
}

public struct TranscriptData: Equatable, Sendable {
    public var language: String
    public var segments: [TranscriptSegmentData]
    public var speakers: [TranscriptSpeakerData]
}

public enum TranscriptError: Error, Equatable, LocalizedError {
    case unsupportedSchema(Int)
    case corrupt
    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let v): return "Расшифровка создана более новой версией приложения (схема \(v)). Обновите приложение, чтобы её открыть."
        case .corrupt: return "Файл расшифровки повреждён и не читается."
        }
    }
}

public enum TranscriptLoader {
    private struct Raw: Decodable {
        struct Interval: Decodable { var startSec: Double?; var endSec: Double? }
        struct Segment: Decodable { var id: String?; var startSec: Double?; var endSec: Double?; var track: String?
            var speakerId: String?; var text: String? }
        struct Speaker: Decodable { var id: String?; var track: String?; var name: String?; var source: String?
            var confidence: Double?; var coverage: Double?; var personId: String?; var intervals: [Interval]? }
        var schema: Int?
        var language: String?
        var segments: [Segment]?
        var speakers: [Speaker]?
    }

    public static func load(_ url: URL) throws -> TranscriptData {
        guard let data = try? Data(contentsOf: url) else { throw TranscriptError.corrupt }
        return try parse(data)
    }

    public static func parse(_ data: Data) throws -> TranscriptData {
        guard let raw = RawJSON.decode(Raw.self, data: data), let schema = raw.schema else { throw TranscriptError.corrupt }
        guard schema == 1 else { throw TranscriptError.unsupportedSchema(schema) }
        func ok(_ s: Double?, _ e: Double?) -> (Double, Double)? {
            guard let s, let e, s.isFinite, e.isFinite, s >= 0, e > s else { return nil }
            return (s, e)
        }
        var segments: [TranscriptSegmentData] = []
        for (i, s) in (raw.segments ?? []).enumerated() {
            guard let (a, b) = ok(s.startSec, s.endSec), let track = s.track else { continue }
            segments.append(.init(id: s.id ?? "seg-\(i)", start: a, end: b, track: track, speakerID: s.speakerId,
                                  text: s.text ?? ""))
        }
        // Порядок из контракта: начало, mic раньше system, конец, id. Не доверяем файлу — сортируем сами.
        segments.sort { l, r in
            if l.start != r.start { return l.start < r.start }
            if l.track != r.track { return l.track == "mic" }
            if l.end != r.end { return l.end < r.end }
            return l.id < r.id
        }
        let speakers = (raw.speakers ?? []).compactMap { s -> TranscriptSpeakerData? in
            guard let id = s.id, let track = s.track else { return nil }
            let intervals = (s.intervals ?? []).compactMap { i in ok(i.startSec, i.endSec).map { TranscriptInterval(start: $0.0, end: $0.1) } }
            return .init(id: id, track: track, name: s.name, source: s.source, personID: s.personId, confidence: s.confidence,
                         coverage: s.coverage, intervals: intervals)
        }
        return TranscriptData(language: raw.language ?? "und", segments: segments, speakers: speakers)
    }
}

/// Строка расшифровки для показа.
public struct DisplayLine: Equatable, Identifiable, Sendable {
    public var id: String
    public var start: Double
    public var end: Double
    public var track: String
    public var speakerKey: String          // для цвета; "owner", id кластера или "unknown"
    public var colorIndex: Int
    public var name: String
    public var isGuess: Bool               // имя — гипотеза (экран или голосовой банк)
    public var hint: String?               // подсказка про уверенность и покрытие
    public var text: String
    /// Кластер, которому можно назначить человека: только собеседник (`system`) с известным id.
    public var assignableSpeakerID: String? { track == "system" && speakerKey != "unknown" ? speakerKey : nil }
}

/// Говорящий для окна «Кто это?»: показанное имя, источник, человек из банка и речевые интервалы.
public struct SpeakerInfo: Equatable, Sendable, Identifiable {
    public var id: String
    public var track: String
    public var displayName: String
    public var rawName: String?
    public var source: String?
    public var personID: String?
    public var colorIndex: Int
    public var isGuess: Bool
    public var hint: String?
    public var intervals: [TranscriptInterval]
    public var isAssignable: Bool { track == "system" }
}

public struct RibbonBlock: Equatable, Sendable {
    public var track: String
    public var start: Double
    public var end: Double
    public var colorIndex: Int
    public var name: String
}

public struct SpeakerLegend: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var colorIndex: Int
    public var isGuess: Bool
    public var hint: String?
    public var isAssignable: Bool = false
}

public struct TranscriptPresentation: Equatable, Sendable {
    public var lines: [DisplayLine]
    public var speakers: [SpeakerInfo] = []
    public var ribbon: [RibbonBlock]
    public var legend: [SpeakerLegend]
    public var duration: Double
    public var language: String
}

public enum TranscriptPresenter {
    public static let paletteSize = 8

    public static func present(_ t: TranscriptData) -> TranscriptPresentation {
        // «Собеседник N»: порядок по первому интервалу среди кластеров system (как в transcript.md).
        let remote = t.speakers.filter { $0.track == "system" }.sorted {
            let a = $0.intervals.map(\.start).min() ?? .infinity, b = $1.intervals.map(\.start).min() ?? .infinity
            return a != b ? a < b : $0.id < $1.id
        }
        var number: [String: Int] = [:]
        for (i, s) in remote.enumerated() { number[s.id] = i + 1 }
        var color: [String: Int] = ["owner": 0]
        for (i, s) in remote.enumerated() { color[s.id] = 1 + i % (paletteSize - 2) }
        let byID = Dictionary(t.speakers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        func describe(_ speaker: TranscriptSpeakerData?, track: String) -> (key: String, color: Int, name: String, guess: Bool, hint: String?) {
            guard let speaker else {
                return (track == "mic" ? "owner" : "unknown", track == "mic" ? 0 : paletteSize - 1,
                        track == "mic" ? "Я" : "Собеседник", false, nil)
            }
            let isOwner = speaker.track == "mic"
            let name = nonEmpty(speaker.name) ?? (isOwner ? "Я" : "Собеседник \(number[speaker.id] ?? 1)")
            let guess = speaker.name != nil && (speaker.source == "screen" || speaker.source == "voice-bank")
            return (speaker.id, isOwner ? 0 : color[speaker.id] ?? 1, name, guess, guess ? hint(speaker) : nil)
        }

        let lines = t.segments.map { s -> DisplayLine in
            let d = describe(s.speakerID.flatMap { byID[$0] } ?? (s.track == "mic" ? byID["owner"] : nil), track: s.track)
            return DisplayLine(id: s.id, start: s.start, end: s.end, track: s.track, speakerKey: d.key, colorIndex: d.color,
                               name: d.name, isGuess: d.guess, hint: d.hint, text: collapse(s.text))
        }
        var ribbon: [RibbonBlock] = []
        var legend: [SpeakerLegend] = []
        var infos: [SpeakerInfo] = []
        for s in t.speakers.sorted(by: { ($0.track == "mic" ? 0 : 1, $0.id) < ($1.track == "mic" ? 0 : 1, $1.id) }) {
            let d = describe(s, track: s.track)
            legend.append(.init(id: s.id, name: d.name, colorIndex: d.color, isGuess: d.guess, hint: d.hint, isAssignable: s.track == "system"))
            infos.append(.init(id: s.id, track: s.track, displayName: d.name, rawName: nonEmpty(s.name), source: s.source, personID: s.personID,
                               colorIndex: d.color, isGuess: d.guess, hint: d.hint, intervals: s.intervals))
            ribbon += s.intervals.map { .init(track: s.track, start: $0.start, end: $0.end, colorIndex: d.color, name: d.name) }
        }
        if ribbon.isEmpty {   // нет интервалов говорящих: рисуем по сегментам
            ribbon = lines.map { .init(track: $0.track, start: $0.start, end: $0.end, colorIndex: $0.colorIndex, name: $0.name) }
        }
        let end = max(t.segments.map(\.end).max() ?? 0, t.speakers.flatMap(\.intervals).map(\.end).max() ?? 0)
        return TranscriptPresentation(lines: lines, speakers: infos, ribbon: ribbon, legend: legend, duration: end, language: t.language)
    }

    static func hint(_ s: TranscriptSpeakerData) -> String {
        let origin = s.source == "voice-bank" ? "по голосу из банка" : "по подписи на экране"
        var parts = ["Имя определено автоматически \(origin) — это предположение."]
        if let c = s.confidence { parts.append("Уверенность \(Int((c * 100).rounded())) %.") }
        if let c = s.coverage { parts.append("Подтверждено для \(Int((c * 100).rounded())) % речи.") }
        return parts.joined(separator: " ")
    }

    static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
    static func collapse(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

/// Какая реплика звучит в момент `t`. Реплики отсортированы по началу; при пересечении выигрывает начавшаяся позже.
public enum LineLocator {
    public static func index(at t: Double, in lines: [DisplayLine]) -> Int? {
        guard !lines.isEmpty, t >= 0 else { return nil }
        var lo = 0, hi = lines.count   // первый элемент с start > t
        while lo < hi { let mid = (lo + hi) / 2; if lines[mid].start <= t { lo = mid + 1 } else { hi = mid } }
        var i = lo - 1
        var steps = 0
        while i >= 0, steps < 24 {
            if t < lines[i].end { return i }
            i -= 1; steps += 1
        }
        return nil
    }

    /// Ближайшая реплика не позже `t` (чтобы подсветка не пропадала в паузах речи не дольше `grace`).
    public static func index(at t: Double, in lines: [DisplayLine], grace: Double) -> Int? {
        if let i = index(at: t, in: lines) { return i }
        var lo = 0, hi = lines.count
        while lo < hi { let mid = (lo + hi) / 2; if lines[mid].start <= t { lo = mid + 1 } else { hi = mid } }
        guard lo > 0 else { return nil }
        var best: Int?
        var i = lo - 1, steps = 0
        while i >= 0, steps < 24 {
            if t - lines[i].end <= grace, best == nil || lines[i].end > lines[best!].end { best = i }
            i -= 1; steps += 1
        }
        return best
    }
}
