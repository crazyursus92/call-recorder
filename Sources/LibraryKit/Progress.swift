import Foundation

/// Строка прогресса `CallRecorder --process` / `--install-model` (JSON Lines).
public struct ProgressEvent: Equatable, Sendable {
    public var stage: String?
    public var status: String
    public var fraction: Double?
    public var errorCode: String?
    public var errorMessage: String?
    public var isFinal: Bool { stage == nil }
}

/// Накопитель кусков stdout: отдаёт целые строки, мусор и чужие схемы пропускает.
public struct ProgressParser {
    private var buffer = Data()
    public init() {}

    private struct Raw: Decodable {
        struct Issue: Decodable { var code: String?; var message: String? }
        var schema: Int?; var stage: String?; var status: String?; var fraction: Double?; var error: Issue?
    }

    public mutating func feed(_ chunk: Data) -> [ProgressEvent] {
        buffer.append(chunk)
        var events: [ProgressEvent] = []
        while let nl = buffer.firstIndex(of: 0x0a) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            if let e = Self.parse(Data(line)) { events.append(e) }
        }
        if buffer.count > 1 << 20 { buffer.removeAll() }   // строка без конца: не копим бесконечно
        return events
    }

    public static func parse(_ line: Data) -> ProgressEvent? {
        guard let raw = RawJSON.decode(Raw.self, data: line), raw.schema == 1, let status = raw.status else { return nil }
        let f = raw.fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        return ProgressEvent(stage: raw.stage, status: status, fraction: f, errorCode: raw.error?.code, errorMessage: raw.error?.message)
    }
}
