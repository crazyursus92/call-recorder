import Foundation

public struct S3Config: Codable, Sendable, Equatable {
    public var endpoint: URL
    public var region: String
    public var bucket: String
    public var prefix: String = "calls"
    public var pathStyle: Bool = true

    public init(endpoint: URL, region: String, bucket: String, prefix: String = "calls", pathStyle: Bool = true) {
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.prefix = prefix
        self.pathStyle = pathStyle
    }

    private enum CodingKeys: String, CodingKey {
        case endpoint, region, bucket, prefix, pathStyle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        endpoint = try c.decode(URL.self, forKey: .endpoint)
        region = try c.decode(String.self, forKey: .region)
        bucket = try c.decode(String.self, forKey: .bucket)
        prefix = try c.decodeIfPresent(String.self, forKey: .prefix) ?? "calls"
        pathStyle = try c.decodeIfPresent(Bool.self, forKey: .pathStyle) ?? true
    }

    /// Проверка конфига для окна настроек: nil = всё хорошо, иначе текст ошибки по-русски.
    /// Нелатинские символы в префиксе допустимы (кодируются в UTF-8 %XX), пробел и «+» тоже.
    public static func validate(_ config: S3Config) -> String? {
        if config.bucket.isEmpty {
            return "Пустое имя бакета."
        }
        let bucketAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        if config.bucket.unicodeScalars.contains(where: { !bucketAllowed.contains($0) }) {
            return "Недопустимые символы в имени бакета: разрешены строчные латинские буквы, цифры, «-» и «.»."
        }
        let scheme = config.endpoint.scheme?.lowercased()
        if (scheme != "http" && scheme != "https") || (config.endpoint.host ?? "").isEmpty {
            return "Неверный эндпойнт: нужен адрес вида https://host[:порт]."
        }
        if config.prefix.hasPrefix("/") {
            return "Префикс не должен начинаться с «/»."
        }
        if config.prefix.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "Недопустимые символы в префиксе: управляющие символы (переносы строк, табуляция)."
        }
        if config.region.isEmpty {
            return "Пустой регион."
        }
        return nil
    }
}

public struct S3Credentials: Sendable, Equatable {
    public let accessKeyId: String
    public let secretAccessKey: String

    public init(accessKeyId: String, secretAccessKey: String) {
        self.accessKeyId = accessKeyId
        self.secretAccessKey = secretAccessKey
    }
}

public enum UploadState: String, Codable, Sendable {
    case pending, uploading, waitingRetry, done, failed
}

public struct UploadItemStatus: Sendable, Equatable {
    public let recordingId: String
    public let state: UploadState
    public let bytesSent: Int64
    public let bytesTotal: Int64
    public let attempts: Int
    public let lastError: String?
    public let nextRetryAt: Date?

    public init(recordingId: String, state: UploadState, bytesSent: Int64, bytesTotal: Int64,
                attempts: Int, lastError: String?, nextRetryAt: Date?) {
        self.recordingId = recordingId
        self.state = state
        self.bytesSent = bytesSent
        self.bytesTotal = bytesTotal
        self.attempts = attempts
        self.lastError = lastError
        self.nextRetryAt = nextRetryAt
    }
}

/// Часть multipart-загрузки: номер и ETag, полученный от сервера.
public struct UploadedPart: Codable, Sendable, Equatable {
    public let number: Int
    public let etag: String

    public init(number: Int, etag: String) {
        self.number = number
        self.etag = etag
    }
}
