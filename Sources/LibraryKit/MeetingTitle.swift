import Foundation

/// Название встречи, заданное человеком: `title.json` в каталоге записи.
/// `meta.json` пишет запись при финализации и не меняется; своё название важнее названия окна и заметки.
public enum MeetingTitle {
    public static let fileName = "title.json"
    public static let schema = 1
    public static let maxLength = 200

    private struct File: Codable {
        var schema: Int
        var title: String
        var updatedAt: String
        enum CodingKeys: String, CodingKey { case schema, title, updatedAt = "updated_at" }
    }

    /// Пробелы по краям убраны, переводы строк и повторы пробелов — один пробел, длина ограничена. Пустое — nil.
    public static func normalize(_ raw: String) -> String? {
        let flat = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !flat.isEmpty else { return nil }
        return String(flat.prefix(maxLength)).trimmingCharacters(in: .whitespaces)
    }

    /// Своё название или nil: файла нет, он битый, другой схемы или пустой.
    public static func read(_ directory: URL) -> String? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)),
              let file = try? JSONDecoder().decode(File.self, from: data), file.schema == schema else { return nil }
        return normalize(file.title)
    }

    /// Сохраняет название; пустое удаляет файл, и встреча снова называется как раньше. Каталог не создаёт.
    public static func write(_ raw: String, in directory: URL, now: Date = Date()) throws {
        let url = directory.appendingPathComponent(fileName)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CocoaError(.fileNoSuchFile)
        }
        guard let title = normalize(raw) else {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        let formatter = ISO8601DateFormatter()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(File(schema: schema, title: title, updatedAt: formatter.string(from: now)))
            .write(to: url, options: .atomic)
    }
}
