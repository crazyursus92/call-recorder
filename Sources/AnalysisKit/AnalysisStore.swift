import CryptoKit
import Foundation

/// Последний успешный результат одного шаблона.
public struct AnalysisRecord: Codable, Equatable, Sendable {
    public var template: String
    public var service: String
    public var model: String?
    public var createdAt: Date
    public var transcriptSHA256: String
    public var text: String

    public init(template: String, service: String, model: String?, createdAt: Date, transcriptSHA256: String, text: String) {
        self.template = template
        self.service = service
        self.model = model
        self.createdAt = createdAt
        self.transcriptSHA256 = transcriptSHA256
        self.text = text
    }

    enum CodingKeys: String, CodingKey {
        case template, service, model, text
        case createdAt = "created_at"
        case transcriptSHA256 = "transcript_sha256"
    }
}

/// `analysis.json` в папке записи: права 0600, атомарная замена. В S3 и в `transcript.*` не попадает.
public enum AnalysisStore {
    public static let fileName = "analysis.json"
    static let schema = 1

    private struct File: Codable { var schema: Int; var results: [AnalysisRecord] }
    private struct Header: Decodable { var schema: Int }

    /// Битый файл и чужая схема читаются как «результатов нет».
    public static func load(_ directory: URL) -> [AnalysisRecord] {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(File.self, from: data), file.schema == schema else { return [] }
        return file.results
    }

    /// Файл другой схемы (например, от более новой версии) не перезаписываем.
    static func checkWritable(_ directory: URL) throws {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)),
              let header = try? JSONDecoder().decode(Header.self, from: data) else { return }
        if header.schema != schema { throw AnalysisError.foreignResults }
    }

    /// Папку записи не создаёт: если её удалили, это ошибка.
    public static func save(_ record: AnalysisRecord, in directory: URL) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AnalysisError.recordingRemoved
        }
        try checkWritable(directory)
        let file = File(schema: schema, results: load(directory).filter { $0.template != record.template } + [record])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let temporary = directory.appendingPathComponent(".\(fileName).\(UUID().uuidString)")
        do {
            try writePrivate(try encoder.encode(file), to: temporary)
            guard rename(temporary.path, directory.appendingPathComponent(fileName).path) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            unlink(temporary.path)
            throw AnalysisError.saveFailed
        }
    }

    /// Новый файл, доступный только владельцу, с первого байта.
    static func writePrivate(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        fchmod(fd, 0o600)
        try handle.write(contentsOf: data)
        try handle.close()
    }

    public static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Отпечаток текущей расшифровки: по нему видно, что результат устарел.
    public static func transcriptFingerprint(_ directory: URL) -> String? {
        (try? Data(contentsOf: directory.appendingPathComponent("transcript.json"))).map(fingerprint)
    }
}
