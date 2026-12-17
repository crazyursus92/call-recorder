import Foundation
import SpeakerTimelineTypes

public enum SpeakerIdentity {
    public static func normalized(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "ё", with: "е")
            .trimmingCharacters(in: .alphanumerics.inverted)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func inspect(_ name: String) -> (normalized: String, isSelf: Bool) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let marker = #"(?:\s*\((?:я|you|вы)\)|(?:^|\s)вы)$"#
        guard let range = value.range(of: marker, options: .regularExpression) else { return (normalized(value), false) }
        return (normalized(String(value[..<range.lowerBound])), true)
    }

    public static func matches(_ name: String, _ expected: String) -> Bool {
        let a = Array(normalized(name)), b = Array(normalized(expected))
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let length = max(a.count, b.count)
        // Обрезка слева/справа: общий префикс либо непрерывный фрагмент >=70% полного имени.
        let prefix = zip(a, b).prefix(while: { $0 == $1 }).count
        if Double(prefix) / Double(length) >= 0.7 { return true }
        let short = a.count < b.count ? a : b, long = a.count < b.count ? b : a
        if Double(short.count) / Double(length) >= 0.7,
           (0...(long.count - short.count)).contains(where: { Array(long[$0..<($0 + short.count)]) == short }) { return true }
        let cropped = Double(short.count) / Double(length) >= 0.7
        guard cropped || abs(a.count - b.count) <= 2 else { return false }
        var previous = cropped ? [Int](repeating: 0, count: long.count + 1) : Array(0...long.count)
        for (i, char) in short.enumerated() {
            var row = [i + 1]
            for (j, other) in long.enumerated() {
                row.append(min(row[j] + 1, previous[j + 1] + 1, previous[j] + (char == other ? 0 : 1)))
            }
            if row.min()! > 2 { return false }
            previous = row
        }
        return (cropped ? previous.min()! : previous[long.count]) <= 2
    }
}

public struct SpeakerOwnNameFilter {
    private let configured: [String]
    private var learned = Set<String>()
    public init(names: String = "") {
        configured = names.split(separator: ",").map { SpeakerIdentity.normalized(String($0)) }.filter { !$0.isEmpty }
    }
    public mutating func apply(to sample: SpeakerSample) -> SpeakerSample {
        guard let name = sample.name else { return sample }
        let identity = SpeakerIdentity.inspect(name)
        if identity.isSelf, !identity.normalized.isEmpty, learned.count < 16 { learned.insert(identity.normalized) }
        guard identity.isSelf || (configured + Array(learned)).contains(where: { SpeakerIdentity.matches(identity.normalized, $0) }) else { return sample }
        var result = sample
        result.name = nil; result.conf = 0; result.reason = "own-tile"
        return result
    }
}
