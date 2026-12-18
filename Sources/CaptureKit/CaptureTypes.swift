import Foundation
import AudioToolbox

public struct CaptureConfig: Sendable {
    public var bitrate: Int = 64_000
    public var sampleRate: Double = 48_000
    public init() {}
}

public struct CaptureResult: Sendable, Equatable {
    public let directory: URL
    public let micURL: URL
    public let systemURL: URL
    public let startedAt: Date
    public let endedAt: Date
    public let durationSec: Double
    public let sampleRate: Int

    public init(directory: URL, micURL: URL, systemURL: URL, startedAt: Date, endedAt: Date,
                durationSec: Double, sampleRate: Int) {
        self.directory = directory
        self.micURL = micURL
        self.systemURL = systemURL
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSec = durationSec
        self.sampleRate = sampleRate
    }
}

/// Разрешение macOS, без которого запись не начнётся.
public enum CapturePermission: String, Sendable, CaseIterable {
    case microphone, systemAudio

    /// Название, как в Системных настройках.
    public var title: String { self == .microphone ? "Микрофон" : "Запись экрана и системного звука" }
    /// Раздел Системных настроек → Конфиденциальность и безопасность.
    public var settingsURL: URL {
        let anchor = self == .microphone ? "Privacy_Microphone" : "Privacy_AudioCapture"
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

public enum CaptureError: Error, LocalizedError {
    case audio(String, OSStatus)
    case invalid(String)
    case permission(String)
    case missing(CapturePermission)

    public var errorDescription: String? {
        switch self {
        case let .audio(operation, status): return "\(operation): Core Audio \(audioStatus(status))"
        case let .invalid(message): return message
        case let .permission(message): return message
        case let .missing(p): return "Нет разрешения «\(p.title)» в Системных настройках → Конфиденциальность и безопасность"
        }
    }
}

func checkAudio(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw CaptureError.audio(operation, status) }
}

func pcmFormat(rate: Double, channels: UInt32 = 1) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 4 * channels, mFramesPerPacket: 1, mBytesPerFrame: 4 * channels,
        mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
}

struct CaptureManifest: Codable {
    var status: String
    var startedAt: Date
    var endedAt: Date?
    var sampleRate: Int
    var frames: Int64
    var hardwareFormat: HardwareAudioFormat? = nil

    enum CodingKeys: String, CodingKey {
        case status, frames
        case startedAt = "started_at", endedAt = "ended_at", sampleRate = "sample_rate"
        case hardwareFormat = "hardware_format"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(status, forKey: .status)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(endedAt, forKey: .endedAt)
        try c.encode(sampleRate, forKey: .sampleRate)
        try c.encode(frames, forKey: .frames)
        try c.encodeIfPresent(hardwareFormat, forKey: .hardwareFormat)
    }

    func save(in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: directory.appendingPathComponent("capture.json"), options: .atomic)
    }

    static func read(in directory: URL) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Ожидается ISO8601 с зоной")
            }
            return date
        }
        let value = try decoder.decode(Self.self, from: Data(contentsOf: directory.appendingPathComponent("capture.json")))
        guard ["recording", "finalized"].contains(value.status), value.sampleRate == 48_000,
              value.frames >= 0 else { throw CaptureError.invalid("Некорректный capture.json") }
        return value
    }

    func result(in directory: URL) -> CaptureResult {
        let duration = Double(frames) / Double(sampleRate)
        return CaptureResult(directory: directory,
            micURL: directory.appendingPathComponent("mic.m4a"),
            systemURL: directory.appendingPathComponent("system.m4a"),
            startedAt: startedAt, endedAt: endedAt ?? startedAt.addingTimeInterval(duration),
            durationSec: duration, sampleRate: sampleRate)
    }
}

// В ADTS нет encoder delay; сохраняем его отдельно, не расширяя контракт capture.json.
struct EncodingInfo: Codable {
    var primingFrames: UInt32
    static let filename = ".encoding.json"

    func save(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent(Self.filename), options: .atomic)
    }

    static func read(in directory: URL) throws -> Self {
        let url = directory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return Self(primingFrames: 0) }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}
