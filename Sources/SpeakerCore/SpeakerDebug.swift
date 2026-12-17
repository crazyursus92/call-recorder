import Foundation

// Передаётся дочернему процессу: тот не читает UserDefaults или каталог записей ради настроек.
public struct SpeakerTrackerConfiguration: Codable, Equatable {
    public static let environmentKey = "CALLRECORDER_SPEAKER_CONFIG"
    public var debugRoot: URL?
    public var ownNames: String
    public init(debugRoot: URL? = nil, ownNames: String = "") {
        self.debugRoot = debugRoot; self.ownNames = ownNames
    }
}

public enum SpeakerDebugFiles {
    public static func root(dataRoot: URL) -> URL { dataRoot.appendingPathComponent("speaker-debug", isDirectory: true) }
    public static func retentionHours(_ value: Double) -> Double { value.isFinite && value > 0 ? value : 48 }

    // Только реальные непосредственные подкаталоги; ссылки наружу не обходим.
    public static func cleanup(root: URL, retentionHours: Double = 48, now: Date = Date()) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return 0 }
        guard try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else { return 0 }
        let cutoff = now.addingTimeInterval(-Self.retentionHours(retentionHours) * 3600)
        var removed = 0
        for directory in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let attributes = try fm.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  let modified = attributes[.modificationDate] as? Date, modified < cutoff else { continue }
            try fm.removeItem(at: directory); removed += 1
        }
        return removed
    }
}
