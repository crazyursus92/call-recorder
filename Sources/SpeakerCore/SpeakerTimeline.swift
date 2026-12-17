import Foundation
import Darwin

@_exported import SpeakerTimelineTypes

public struct SpeakerClock {
    private let origin: Double
    public init(startedAt: Date, now: Date = Date(), uptime: Double = ProcessInfo.processInfo.systemUptime) {
        origin = uptime - now.timeIntervalSince(startedAt)
    }
    public func time(uptime: Double = ProcessInfo.processInfo.systemUptime) -> Double { max(0, uptime - origin) }
}

public enum SpeakerFiles {
    public static let journal = "speakers.jsonl"
    public static let final = "speakers.json"
    public static func error(_ text: String) -> NSError { NSError(domain: "CallRecorder.Speakers", code: 1,
        userInfo: [NSLocalizedDescriptionKey: text]) }

    public static func captureStart(in directory: URL) throws -> Date {
        let data = try Data(contentsOf: directory.appendingPathComponent("capture.json"))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object["started_at"] as? String else { throw error("Нет начала аудиозаписи") }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: value) else { throw error("Неверное начало аудиозаписи") }
        return date
    }

    // Потоковое восстановление: оборванный последний JSONL-фрагмент отбрасывается.
    @discardableResult
    public static func finalize(in directory: URL, duration: Double? = nil) throws -> Bool {
        let fm = FileManager.default, result = directory.appendingPathComponent(final)
        if fm.fileExists(atPath: result.path) { return true }
        let input = directory.appendingPathComponent(journal)
        guard fm.fileExists(atPath: input.path) else { return false }
        let reader = try FileHandle(forReadingFrom: input)
        defer { try? reader.close() }
        guard flock(reader.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw error("Трекер ещё пишет журнал") }
        defer { flock(reader.fileDescriptor, LOCK_UN) }
        let temp = directory.appendingPathComponent(".speakers-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temp.path, contents: nil) else { throw error("Не создать speakers.json") }
        defer { try? fm.removeItem(at: temp) }
        let writer = try FileHandle(forWritingTo: temp)
        defer { try? writer.close() }
        var buffer = Data(), header = false, first = true, lastT = -Double.infinity
        while let chunk = try reader.read(upToCount: 65536), !chunk.isEmpty {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<newline]); buffer.removeSubrange(...newline)
                if !header {
                    guard let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                          obj["schema"] as? Int == 1, let app = obj["app"] as? String else { throw error("Неверный заголовок speakers.jsonl") }
                    let appJSON = try JSONEncoder().encode(app)
                    try writer.write(contentsOf: Data("{\"schema\":1,\"app\":".utf8))
                    try writer.write(contentsOf: appJSON); try writer.write(contentsOf: Data(",\"samples\":[".utf8))
                    header = true
                } else {
                    let sample = try JSONDecoder().decode(SpeakerSample.self, from: line)
                    guard sample.valid, sample.t >= lastT else { throw error("Неверный сэмпл speakers.jsonl") }
                    lastT = sample.t
                    if let duration, sample.t > duration { continue }
                    if !first { try writer.write(contentsOf: Data(",".utf8)) }
                    try writer.write(contentsOf: JSONEncoder().encode(sample)); first = false
                }
            }
            guard buffer.count <= 65536 else { throw error("Слишком длинная строка speakers.jsonl") }
        }
        guard header else { return false }
        try writer.write(contentsOf: Data("]}\n".utf8)); try writer.synchronize(); try writer.close()
        try fm.moveItem(at: temp, to: result)
        return true
    }
}

public struct SpeakerJournal {
    private let handle: FileHandle
    private var last: SpeakerSample?
    public init(directory: URL, app: String) throws {
        let path = directory.appendingPathComponent(SpeakerFiles.journal).path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw SpeakerFiles.error("Не создать новый speakers.jsonl") }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw SpeakerFiles.error("Журнал занят") }
        var header = try JSONSerialization.data(withJSONObject: ["schema": 1, "app": app]); header.append(10)
        try handle.write(contentsOf: header)
    }
    @discardableResult
    public mutating func append(_ sample: SpeakerSample) throws -> Bool {
        guard sample.valid, last.map({ sample.t >= $0.t }) ?? true else { throw SpeakerFiles.error("Неверный speaker sample") }
        if let last, last.name == sample.name, sample.t - last.t < 10 { return false }
        var data = try JSONEncoder().encode(sample); data.append(10)
        try handle.write(contentsOf: data); last = sample
        return true
    }
    public func close() throws { try handle.synchronize(); try handle.close() }
}

public struct SpeakerWindow: Equatable {
    public let id: UInt32
    public let title: String
    public let area: Double
    public init(id: UInt32, title: String, area: Double) { self.id = id; self.title = title; self.area = area }
    public static func choose(_ windows: [Self], app: String) -> Self? {
        func score(_ window: Self) -> Int {
            let title = window.title.lowercased()
            if ["zoom", "телемост", "яндекс телемост", "yandex telemost", "yandex.telemost"].contains(title) { return -1 }
            if ["настройки", "settings", "zoom workplace", "чат", "chat", "contacts"].contains(where: title.contains) { return -1 }
            if ["zoom meeting", "zoom webinar", "конференц", "встреч", "meeting", "видеозвон", "звонок"].contains(where: title.contains) { return 2 }
            return 0
        }
        let eligible = windows.filter { $0.area > 40000 && score($0) >= 0 }
        let named = eligible.filter { score($0) == 2 }
        if let best = named.max(by: { $0.area < $1.area }) { return best }
        // У Телемоста заголовок может быть названием встречи. Несколько неизвестных окон — пропуск.
        return app == "telemost" && eligible.count == 1 ? eligible.first : nil
    }
}
