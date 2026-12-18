import Foundation

/// Читатели терпимы к незнакомым полям знакомой схемы; ProcessKit сюда намеренно не подключается.
enum RawJSON {
    static func decode<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(type, data: data)
    }
    static func decode<T: Decodable>(_ type: T.Type, data: Data) -> T? {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return try? d.decode(type, from: data)
    }
}

struct RawMeta: Decodable {
    var recordingId: String?
    var startedAt: String?
    var durationSec: Double?
    var app: String?
    var appName: String?
    var windowTitle: String?
    var split: RawSplit?
}
struct RawImport: Decodable { var title: String? }
struct RawSplit: Decodable { var previousId: String?; var nextId: String? }
struct RawSession: Decodable { var app: String?; var appName: String?; var windowTitle: String?; var split: RawSplit? }
struct RawCapture: Decodable { var status: String?; var startedAt: String?; var sampleRate: Double?; var frames: Double? }

struct RawIssue: Decodable { var code: String?; var message: String? }
struct RawStage: Decodable { var status: String?; var attempts: Int?; var error: RawIssue? }
struct RawProcessing: Decodable {
    var schema: Int?
    var asrModel: String?
    var stages: [String: RawStage]?
}

enum LibraryDates {
    static func parse(_ s: String?, using f: ISO8601DateFormatter) -> Date? {
        guard let s else { return nil }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}
