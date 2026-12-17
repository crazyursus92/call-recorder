import Foundation

// Общий контракт API (docs/MCP-API.md). APIKit не знает о RecorderController: приложение отдаёт реализацию RecorderControl.

public struct APIStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case recovering, idle, recording, saving }
    public struct Current: Codable, Equatable, Sendable {
        public var id: String
        public var startedAt: String
        public var manual: Bool
        public var sourceName: String
        public var title: String?
        public init(id: String, startedAt: String, manual: Bool, sourceName: String, title: String?) {
            self.id = id; self.startedAt = startedAt; self.manual = manual; self.sourceName = sourceName; self.title = title
        }
        enum CodingKeys: String, CodingKey { case id, manual, title, startedAt = "started_at", sourceName = "source_name" }
    }

    public var state: State
    public var autoRecord: Bool
    public var recording: Current?
    public var lastRecordingID: String?
    public var error: String?
    public var appVersion: String

    public init(state: State, autoRecord: Bool, recording: Current? = nil, lastRecordingID: String? = nil,
                error: String? = nil, appVersion: String) {
        self.state = state; self.autoRecord = autoRecord; self.recording = recording
        self.lastRecordingID = lastRecordingID; self.error = error; self.appVersion = appVersion
    }
    enum CodingKeys: String, CodingKey {
        case state, recording, error, autoRecord = "auto_record", lastRecordingID = "last_recording_id", appVersion = "app_version"
    }
}

public enum APICommand: String, Sendable { case start, stop, split }

public struct APICommandResult: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case started, stopped, split, busy, failed
        case alreadyRecording = "already_recording", notRecording = "not_recording"
    }
    public var outcome: Outcome
    public var changed: Bool
    public var status: APIStatus
    public init(outcome: Outcome, changed: Bool, status: APIStatus) {
        self.outcome = outcome; self.changed = changed; self.status = status
    }
}

/// Что приложение даёт серверу.
public protocol RecorderControl: Sendable {
    func status() async -> APIStatus
    /// Возвращается после реальной смены состояния (до 5 с).
    func perform(_ command: APICommand) async -> APICommandResult
    /// Текущая и прежняя папки записей.
    func recordingFolders() async -> [URL]
}
