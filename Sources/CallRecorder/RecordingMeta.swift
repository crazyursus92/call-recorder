import Foundation

struct RecordingSplit: Codable, Equatable {
    enum Reason: String, Codable { case titleChanged = "title-changed", manual }
    var reason: Reason
    var previousID: String? = nil
    var nextID: String? = nil
    enum CodingKeys: String, CodingKey { case reason; case previousID = "previous_id", nextID = "next_id" }
}

struct SavedRecording: Equatable {
    var id: String
    var durationSec: Int
    var directory: URL
}

/// Схема meta.json (SPEC.md), поле в поле.
struct RecordingMeta: Codable {
    struct Track: Codable { let file: String; let role: String }
    struct Tracks: Codable { let mic: Track; let system: Track }

    let schema = 1
    let recordingId: String
    let startedAt: String
    let endedAt: String
    let durationSec: Int
    let app: String
    let appName: String
    let windowTitle: String?
    let tracks = Tracks(mic: Track(file: "mic.m4a", role: "owner"),
                        system: Track(file: "system.m4a", role: "others"))
    let sampleRate: Int
    let device: String
    let appVersion: String
    struct Speakers: Codable { var file = "speakers.json"; var schema = 1 }
    var speakers: Speakers? = nil
    var split: RecordingSplit? = nil

    enum CodingKeys: String, CodingKey {
        case schema, app, tracks, device, speakers, split
        case recordingId = "recording_id", startedAt = "started_at", endedAt = "ended_at"
        case durationSec = "duration_sec", appName = "app_name", windowTitle = "window_title"
        case sampleRate = "sample_rate", appVersion = "app_version"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(recordingId, forKey: .recordingId)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(endedAt, forKey: .endedAt)
        try c.encode(durationSec, forKey: .durationSec)
        try c.encode(app, forKey: .app)
        try c.encode(appName, forKey: .appName)
        try c.encode(windowTitle, forKey: .windowTitle)   // null, если заголовка нет
        try c.encode(tracks, forKey: .tracks)
        try c.encode(sampleRate, forKey: .sampleRate)
        try c.encode(device, forKey: .device)
        try c.encode(appVersion, forKey: .appVersion)
        try c.encodeIfPresent(speakers, forKey: .speakers)
        try c.encodeIfPresent(split, forKey: .split)
    }
}

/// session.json: актуальные источник, название встречи и связи частей.
struct SessionInfo: Codable, Equatable {
    var app: String
    var appName: String
    var windowTitle: String?
    var split: RecordingSplit? = nil
    enum CodingKeys: String, CodingKey { case app, appName = "app_name", windowTitle = "window_title", split }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(app, forKey: .app)
        try c.encode(appName, forKey: .appName)
        try c.encode(windowTitle, forKey: .windowTitle)
        try c.encodeIfPresent(split, forKey: .split)
    }
}

enum Iso {
    /// Локальное время с зоной: 2026-12-05T14:30:12+03:00
    static func string(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }
    static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

enum JSONFile {
    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        try enc.encode(value).write(to: url, options: .atomic)
    }
}
