import Foundation

/// Состояние загрузки одного файла записи (часть upload.json).
struct FileProgress: Codable, Equatable {
    var state: UploadState = .pending
    var bytesTotal: Int64 = 0
    var bytesSent: Int64 = 0
    var etag: String?
    var uploadId: String?
    var parts: [UploadedPart] = []
}

/// Несекретное назначение загрузки: все три объекта записи идут в одно назначение.
/// Креды сюда не попадают — только Keychain.
struct UploadDestination: Codable, Equatable {
    var endpoint: String
    var region: String
    var bucket: String
    var prefix: String
    var pathStyle: Bool

    init(config: S3Config) {
        var ep = config.endpoint.absoluteString
        while ep.hasSuffix("/") { ep.removeLast() }
        endpoint = ep
        region = config.region
        bucket = config.bucket
        prefix = config.prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        pathStyle = config.pathStyle
    }
}

/// upload.json в каталоге записи. Пишется атомарно после каждой части.
struct RecordingProgress: Codable {
    var recordingId: String
    var files: [String: FileProgress] = [:]
    var state: UploadState = .pending
    var attempts: Int = 0
    var lastError: String?
    var nextRetryAt: Date?
    var uploadedAt: Date?
    var destination: UploadDestination?

    enum CodingKeys: String, CodingKey {
        case recordingId = "recording_id"
        case files, state, attempts
        case lastError = "last_error"
        case nextRetryAt = "next_retry_at"
        case uploadedAt = "uploaded_at"
        case destination
    }
}

/// Элемент <root>/upload-queue.json.
struct QueueEntry: Codable, Equatable {
    var recordingId: String
    var directory: String
    var enqueuedAt: Date

    enum CodingKeys: String, CodingKey {
        case recordingId = "recording_id"
        case directory
        case enqueuedAt = "enqueued_at"
    }
}

struct QueueFile: Codable {
    var items: [QueueEntry] = []
}

enum UploadLocalError: Error {
    case notConfigured
    case fileMissing(String)
    case invalidConfig(String)

    var userMessage: String {
        switch self {
        case .notConfigured: return "S3 не настроен: укажите эндпойнт, бакет и ключи в настройках."
        case .fileMissing(let name): return "Файл не найден: \(name)"
        case .invalidConfig(let text): return text
        }
    }
}

/// Атомарная запись JSON: временный файл + rename (Data.write .atomic).
enum AtomicJSON {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try encoder().encode(value)
        try data.write(to: url, options: .atomic)
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder().decode(type, from: data)
    }
}
