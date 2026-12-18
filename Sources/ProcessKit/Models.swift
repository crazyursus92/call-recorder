import Foundation
import Darwin
import VoiceBank

@propertyWrapper public struct JSONNull<Value: Codable & Equatable>: Codable, Equatable {
    public var wrappedValue: Value?
    public init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
    public init(from decoder: Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(Value?.self) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

public enum ProcessingJSON {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }
    public static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try decode(type, from: Data(contentsOf: url))
    }
    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try encode(value).write(to: url, options: .atomic)
    }
    public static func writePrivate<T: Encodable>(_ value: T, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".private-" + UUID().uuidString)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try output.write(contentsOf: encode(value))
        try output.synchronize()
        try output.close()
        guard rename(temporary.path, url.path) == 0 else { throw POSIXError(.EIO) }
    }
}

public enum ProcessingStage: String, Codable, CaseIterable {
    case transcribeMic = "transcribe-mic", transcribeSystem = "transcribe-system"
    case diarize, identify, export, llm
    public static let executable = Array(allCases.dropLast())
}

public enum StageStatus: String, Codable {
    case pending, running, succeeded, blocked, failed, cancelled, disabled
}

public struct ModelID: RawRepresentable, Hashable, Codable, Sendable {
    public static let turbo = ModelID(rawValue: "large-v3-turbo")!
    public static let large = ModelID(rawValue: "large-v3")!
    public static let diarizer = ModelID(rawValue: "community-1")!
    public let rawValue: String
    public var engine: String { self == .diarizer ? "fluidaudio" : "whisperkit" }

    public init?(rawValue: String) {
        let bytes = rawValue.utf8
        guard (1...128).contains(bytes.count), bytes.first != 46,
              bytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || [45, 46, 95].contains($0) }) else { return nil }
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let id = Self(rawValue: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Недопустимый ID модели.")
        }
        self = id
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct ModelVersion: Codable, Equatable {
    public let engine: String
    public let engineVersion: String
    public let id: ModelID
    public let revision: String
    public init(engine: String, engineVersion: String, id: ModelID, revision: String) {
        self.engine = engine; self.engineVersion = engineVersion; self.id = id; self.revision = revision
    }
}

public struct DiarizationCheckpoint: Codable {
    public var schema = 1
    public let clusters: [TranscriptSpeaker]
    public let model: ModelVersion?
    public let embeddings: [VoiceEmbedding]

    public init(clusters: [TranscriptSpeaker], model: ModelVersion?, embeddings: [VoiceEmbedding] = []) {
        self.clusters = clusters
        self.model = model
        self.embeddings = embeddings
    }

    public var voiceModel: VoiceModel? {
        model.map { VoiceModel(engine: $0.engine, engineVersion: $0.engineVersion, id: $0.id.rawValue, revision: $0.revision) }
    }

    static func read(from url: URL) throws -> Self {
        let data = try Data(contentsOf: url)
        if let legacy = try? ProcessingJSON.decode([TranscriptSpeaker].self, from: data) {
            return Self(clusters: legacy, model: nil)
        }
        let result = try ProcessingJSON.decode(Self.self, from: data)
        guard result.schema == 1 else { throw ProcessingIssue("unsupported_schema", "Версия диаризации не поддерживается.") }
        let grouped = Dictionary(grouping: result.clusters, by: \.id)
        let compatible = result.embeddings.allSatisfy { embedding in
            guard embedding.isUsable, let cluster = grouped[embedding.speakerId]?.first else { return false }
            return embedding.intervals.allSatisfy { span in
                let embedded = SpeechInterval(span.startSec, span.endSec)
                return TranscriptBuilder.voiced(cluster.intervals, inside: embedded) + 0.001 >= span.duration
            }
        }
        guard grouped.count == result.clusters.count,
              result.clusters.allSatisfy({ cluster in
                  cluster.track == .system && !cluster.id.isEmpty && cluster.intervals.allSatisfy(\.isValid)
                      && zip(cluster.intervals, cluster.intervals.dropFirst()).allSatisfy { $0.endSec <= $1.startSec }
              }),
              Set(result.embeddings.map(\.speakerId)).count == result.embeddings.count,
              (result.model?.id == .diarizer || result.embeddings.isEmpty), compatible else {
            throw ProcessingIssue("processing_failed", "Повреждён результат диаризации.")
        }
        return result
    }
}

public struct ProcessingIssue: LocalizedError, Codable, Equatable {
    public let code: String
    public let message: String
    public var errorDescription: String? { message }
    public init(_ code: String, _ message: String) { self.code = code; self.message = message }
}

public struct StageState: Codable, Equatable {
    public var status: StageStatus = .pending
    public var attempts = 0
    @JSONNull public var startedAt: Date? = nil
    @JSONNull public var finishedAt: Date? = nil
    @JSONNull public var error: ProcessingIssue? = nil
    public var models: [String: ModelVersion] = [:]
}

public struct ProcessingState: Codable, Equatable {
    public var schema = 1
    public var revision = 0
    public var updatedAt = Date()
    public var asrModel: ModelID = .turbo
    public var stages = Dictionary(uniqueKeysWithValues: ProcessingStage.allCases.map {
        ($0.rawValue, StageState(status: $0 == .llm ? .disabled : .pending))
    })
    public init() {}
    public subscript(_ stage: ProcessingStage) -> StageState {
        get { stages[stage.rawValue] ?? StageState() }
        set { stages[stage.rawValue] = newValue }
    }
}

public enum Track: String, Codable { case mic, system }

public struct SpeechInterval: Codable, Equatable {
    public var startSec: Double
    public var endSec: Double
    public init(_ start: Double, _ end: Double) { startSec = start; endSec = end }
    var duration: Double { endSec - startSec }
    var isValid: Bool { startSec.isFinite && endSec.isFinite && startSec >= 0 && endSec > startSec }
    func overlap(_ other: Self) -> Double { max(0, min(endSec, other.endSec) - max(startSec, other.startSec)) }
}

public struct TranscriptWord: Codable, Equatable {
    public var text: String
    public var startSec: Double
    public var endSec: Double
    @JSONNull public var confidence: Double?
    public init(text: String, start: Double, end: Double, confidence: Double?) {
        self.text = text; startSec = start; endSec = end; self.confidence = confidence
    }
    var interval: SpeechInterval { .init(startSec, endSec) }
}

public struct TranscriptSegment: Codable, Equatable {
    public var id: String
    public var startSec: Double
    public var endSec: Double
    public var track: Track
    @JSONNull public var speakerId: String?
    public var text: String
    public var words: [TranscriptWord]
    @JSONNull public var confidence: Double?
    public init(id: String, start: Double, end: Double, track: Track, speakerId: String? = nil,
                text: String, words: [TranscriptWord] = [], confidence: Double? = nil) {
        self.id = id; startSec = start; endSec = end; self.track = track; self.speakerId = speakerId
        self.text = text; self.words = words; self.confidence = confidence
    }
    var interval: SpeechInterval { .init(startSec, endSec) }
}

public enum SpeakerSource: String, Codable {
    case screen, voiceBank = "voice-bank", manual, owner
}

public struct TranscriptSpeaker: Codable, Equatable {
    public var id: String
    public var track: Track
    @JSONNull public var name: String?
    @JSONNull public var source: SpeakerSource?
    @JSONNull public var personId: String?
    @JSONNull public var confidence: Double?
    @JSONNull public var coverage: Double?
    public var intervals: [SpeechInterval]
    public init(id: String, track: Track, name: String? = nil, source: SpeakerSource? = nil,
                personId: String? = nil, confidence: Double? = nil, coverage: Double? = nil, intervals: [SpeechInterval]) {
        self.id = id; self.track = track; self.name = name; self.source = source; self.personId = personId
        self.confidence = confidence; self.coverage = coverage; self.intervals = intervals
    }
}

public struct Transcript: Codable, Equatable {
    public var schema = 1
    public var language: String
    public var segments: [TranscriptSegment]
    public var speakers: [TranscriptSpeaker]
    public init(language: String, segments: [TranscriptSegment], speakers: [TranscriptSpeaker]) {
        self.language = language; self.segments = segments; self.speakers = speakers
    }
}

public struct SpeakerOverrides: Codable, Equatable {
    public var schema = 1
    public var overrides: [Correction]
    public struct Correction: Codable, Equatable {
        public var speakerId: String
        @JSONNull public var name: String?
        @JSONNull public var personId: String?
        public var intervals: [SpeechInterval]
        public init(speakerId: String, name: String?, personId: String?, intervals: [SpeechInterval]) {
            self.speakerId = speakerId; self.name = name; self.personId = personId; self.intervals = intervals
        }
    }
    public init(overrides: [Correction]) { self.overrides = overrides }
}

public struct TrackTranscript: Codable {
    public var language: String
    public var segments: [TranscriptSegment]
    public var speech: [SpeechInterval]
    public init(language: String, segments: [TranscriptSegment], speech: [SpeechInterval]) {
        self.language = language; self.segments = segments; self.speech = speech
    }
}
