import Foundation

public struct VoicePerson: Codable, Equatable {
    public let personId: String
    public let name: String
    public let aliases: [String]
}

public struct VoiceModel: Codable, Equatable {
    public let engine: String
    public let engineVersion: String
    public let id: String
    public let revision: String

    public init(engine: String, engineVersion: String, id: String, revision: String) {
        self.engine = engine
        self.engineVersion = engineVersion
        self.id = id
        self.revision = revision
    }

    var comparisonKey: [String] { [engine, id, revision] }
}

public struct VoiceInterval: Codable, Equatable {
    public let startSec: Double
    public let endSec: Double
    public init(start: Double, end: Double) { startSec = start; endSec = end }
    public var duration: Double { endSec - startSec }
    public var isValid: Bool { startSec.isFinite && endSec.isFinite && startSec >= 0 && endSec > startSec }
}

public struct VoiceEmbedding: Codable {
    public let speakerId: String
    public let cleanSeconds: Double
    public let intervals: [VoiceInterval]
    public let vector: [Float]

    public init(speakerId: String, cleanSeconds: Double, intervals: [VoiceInterval], vector: [Float]) {
        self.speakerId = speakerId
        self.cleanSeconds = cleanSeconds
        self.intervals = intervals
        self.vector = vector
    }

    public var isUsable: Bool {
        guard !speakerId.isEmpty, cleanSeconds.isFinite, cleanSeconds >= 5,
              !intervals.isEmpty, intervals.allSatisfy(\.isValid), vector.count == 256,
              Self.unitVector(vector) != nil else { return false }
        let pairs = zip(intervals, intervals.dropFirst())
        return pairs.allSatisfy { $0.endSec <= $1.startSec }
            && abs(intervals.reduce(0) { $0 + $1.duration } - cleanSeconds) < 0.001
    }

    static func unitVector(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return nil }
        let length = sqrt(vector.reduce(0.0) { $0 + Double($1) * Double($1) })
        guard length.isFinite, length > 0 else { return nil }
        return vector.map { Float(Double($0) / length) }
    }

    public static func centroid(_ vectors: [[Float]]) -> [Float]? {
        let vectors = vectors.filter { $0.count == 256 }.compactMap(unitVector)
        guard !vectors.isEmpty else { return nil }
        var sum = [Float](repeating: 0, count: 256)
        for vector in vectors {
            for index in sum.indices { sum[index] += vector[index] }
        }
        return unitVector(sum)
    }
}

public enum VoiceOrigin: String, Codable { case manual, confirmed }

public struct VoiceSample: Codable {
    public let recordingId: String
    public let speakerId: String
    public var track: String = "system"
    public let intervals: [VoiceInterval]
    public let cleanSeconds: Double
    public let source: VoiceOrigin
    public let model: VoiceModel
}

public struct VoicePersonSummary: Codable {
    public let personId: String
    public let name: String
    public let aliases: [String]
    public let recordingCount: Int
    public let samples: [VoiceSample]
}

public struct VoiceCorrection {
    public let speakerId: String
    public let personId: String?
    public let intervals: [VoiceInterval]
}

public enum VoiceSelection {
    case person(String)
    case name(String, createNew: Bool)
    case none
}

public struct VoiceCandidate: Codable, Equatable {
    public let personId: String
    public let name: String
}

public enum VoiceBankError: Error {
    case invalid
    case notFound
    case busy
    case unsupportedSchema
    case storage
    case personExists([VoiceCandidate])
}

public struct VoiceSnapshot {
    public static let minimumSimilarity = 0.55
    public static let minimumMargin = 0.10

    public enum Match {
        case none, ambiguous
        case person(VoicePerson, score: Double)
    }

    let people: [String: VoicePerson]
    let redirects: [String: String]
    public let corrections: [VoiceCorrection]
    let vectors: [String: [[Float]]]

    static let empty = VoiceSnapshot(people: [:], redirects: [:], corrections: [], vectors: [:])

    public func person(_ id: String) -> VoicePerson? { people[redirects[id] ?? id] }

    public func match(_ embedding: VoiceEmbedding) -> Match {
        guard embedding.isUsable, let query = VoiceEmbedding.unitVector(embedding.vector) else { return .none }
        let ranked = vectors.compactMap { personId, samples -> (VoicePerson, Double)? in
            guard let person = people[personId],
                  let best = samples.filter({ $0.count == query.count }).map({ vector in
                      zip(query, vector).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
                  }).max() else { return nil }
            return (person, best)
        }.sorted { (-$0.1, $0.0.personId) < (-$1.1, $1.0.personId) }
        guard let best = ranked.first, best.1 >= Self.minimumSimilarity else { return .none }
        if ranked.count > 1, best.1 - ranked[1].1 < Self.minimumMargin { return .ambiguous }
        return .person(best.0, score: min(1, best.1))
    }
}
