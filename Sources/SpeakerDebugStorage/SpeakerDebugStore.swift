import Foundation
import SpeakerCore

public final class SpeakerDebugStore {
    public let directory: URL
    public private(set) var bytesWritten: Int
    public private(set) var imagesExhausted = false
    private let limit: Int
    private var last: SpeakerSample?

    public init(root: URL, recordingID: String, byteLimit: Int = 300_000_000) throws {
        guard !recordingID.isEmpty, recordingID != ".", recordingID != "..", !recordingID.contains("/"),
              !recordingID.contains("\0") else { throw SpeakerFiles.error("Неверный recording_id диагностики") }
        directory = root.appendingPathComponent(recordingID, isDirectory: true)
        let fm = FileManager.default
        for url in [root, directory] where fm.fileExists(atPath: url.path) {
            guard try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw SpeakerFiles.error("Каталог диагностики не должен быть ссылкой")
            }
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        bytesWritten = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).reduce(0) {
            $0 + ((try fm.attributesOfItem(atPath: $1.path)[.size] as? NSNumber)?.intValue ?? 0)
        }
        limit = max(0, byteLimit)
        imagesExhausted = bytesWritten >= limit || fm.fileExists(atPath: directory.appendingPathComponent(".images-exhausted").path)
    }

    @discardableResult
    public func append(_ sample: SpeakerSample, metadata: [String: Any], jpeg: () throws -> Data?) throws -> Bool {
        guard sample.valid else { throw SpeakerFiles.error("Неверный сэмпл диагностики") }
        if let last {
            guard sample.t - last.t >= 2,
                  sample.t - last.t >= 30 || last.name != sample.name || last.reason != sample.reason else { return false }
        }
        // Foundation с locale игнорирует 0-padding у %f на некоторых macOS.
        let timestamp = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), sample.t)
        let stem = "t" + String(repeating: "0", count: max(0, 10 - timestamp.count)) + timestamp + "-" + UUID().uuidString
        var object = metadata
        object["t"] = sample.t
        object["result"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sample))
        object["image"] = NSNull()
        var image: Data?
        if !imagesExhausted {
            do { image = try jpeg() }
            catch { object["image_error"] = String(describing: error) }
        }
        if image != nil { object["image"] = stem + ".jpg" }
        object["image_limit_reached"] = imagesExhausted
        var json = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        if let candidate = image, candidate.count + json.count > max(0, limit - bytesWritten) {
            image = nil; imagesExhausted = true
            object["image"] = NSNull(); object["image_limit_reached"] = true
            json = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        if let image { try write(image, to: directory.appendingPathComponent(stem + ".jpg")) }
        try write(json, to: directory.appendingPathComponent(stem + ".json"))
        imagesExhausted = imagesExhausted || bytesWritten >= limit
        if imagesExhausted, !FileManager.default.fileExists(atPath: directory.appendingPathComponent(".images-exhausted").path) {
            try write(Data(), to: directory.appendingPathComponent(".images-exhausted"))
        }
        // mtime означает последнюю активность, а не время создания звонка.
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: directory.path)
        last = sample
        return true
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        bytesWritten += data.count
    }
}
