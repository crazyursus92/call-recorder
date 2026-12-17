import Foundation

enum MeetingTitle {
    static let generic = ["zoom", "zoom workplace", "connecting...", "connecting…", "menu window", "call", "телемост", "яндекс телемост",
                                 "yandex telemost", "zoom floating video window", "here's a recap of your meeting"]
    static let applicationSuffixes = ["яндекс телемост", "yandex telemost", "телемост", "zoom workplace", "zoom"]

    static func normalize(_ raw: String?) -> String? {
        guard var value = raw?.split(whereSeparator: \.isWhitespace).joined(separator: " "), !value.isEmpty else { return nil }
        for app in applicationSuffixes {
            for separator in [" — ", " – ", " - "] where value.lowercased().hasSuffix(separator + app) {
                value = String(value.dropLast(separator.count + app.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Типографский апостроф приводим к прямому, чтобы заголовок совпал со служебным.
        let lower = value.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        return value.isEmpty || lower.hasPrefix("zoom meeting") || generic.contains(lower) ? nil : value
    }
    static func same(_ lhs: String, _ rhs: String) -> Bool { lhs.caseInsensitiveCompare(rhs) == .orderedSame }
}

// Не менее двух последовательных наблюдений и 20 секунд с первого B.
// При периоде 10 с это обычно три наблюдения; пропуск/возврат A сбрасывает кандидата.
struct MeetingTitleState {
    enum Action: Equatable { case none, refine(String), rotate(String) }
    private(set) var current: String?
    private var candidate: String?
    private var firstSeen: Date?
    private var observations = 0

    init(title: String?) { current = MeetingTitle.normalize(title) }
    mutating func observe(_ raw: String?, at now: Date, recordingAge: TimeInterval) -> Action {
        guard let title = MeetingTitle.normalize(raw) else { clearCandidate(); return .none }
        guard let current else { self.current = title; clearCandidate(); return .refine(title) }
        if MeetingTitle.same(current, title) { clearCandidate(); return .none }
        if recordingAge < 60 { self.current = title; clearCandidate(); return .refine(title) }
        if candidate.map({ MeetingTitle.same($0, title) }) != true || firstSeen.map({ now < $0 }) == true {
            candidate = title; firstSeen = now; observations = 1
            return .none
        }
        observations += 1
        return observations >= 2 && now.timeIntervalSince(firstSeen ?? now) >= 20 ? .rotate(title) : .none
    }
    private mutating func clearCandidate() { candidate = nil; firstSeen = nil; observations = 0 }
}
