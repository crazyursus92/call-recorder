import Foundation
import CaptureKit
import DetectKit
import UploadKit

// Порты контроллера: реальные CallCapture/CallDetector/UploadQueue подключаются расширениями, в тестах — фейки.

protocol CapturePort: AnyObject {
    var onError: ((Error) -> Void)? { get set }
    func start() throws
    func stop() throws -> CaptureResult
}
extension CallCapture: CapturePort {}

@MainActor
protocol DetectorPort: AnyObject {
    var onStart: ((MicClient) -> Void)? { get set }
    var onStop: (() -> Void)? { get set }
    var isCallActive: Bool { get }
    var isReady: Bool { get }
    func start()
    func stop()
    func update(config: DetectorConfig)
    func suppressUntilMicReleased()
    func reset()
}
extension CallDetector: DetectorPort {}

protocol QueuePort: AnyObject {
    var onChange: (@Sendable ([UploadItemStatus]) -> Void)? { get set }
    func enqueue(recordingDirectory: URL, recordingId: String)
    func start()
    func retryNow()
    func cleanup(retentionDays: Int, recordings: URL)
    func configChanged()
    func statuses() -> [UploadItemStatus]
    /// Выгрузка выключена: воркер стоит, очередь на диске сохраняется.
    func suspend()
    /// Перенос каталога записи: hold → (перенос) → relocate или release.
    func hold(recordingId: String) -> Bool
    func relocate(recordingId: String, to directory: URL)
    func release(recordingId: String)
    func discard(recordingIds: [String])
}
extension UploadQueue: QueuePort {}

/// Где выполнять тяжёлую работу и возвращаться на main (в тестах — управляемые очереди).
struct Executors {
    var background: (@escaping () -> Void) -> Void
    var main: (@escaping () -> Void) -> Void

    static let live = Executors(
        background: { job in DispatchQueue.global(qos: .userInitiated).async { job() } },
        main: { job in DispatchQueue.main.async { job() } })
}

/// Снимок настроек: читается за один раз и применяется целиком.
struct SettingsSnapshot: Equatable {
    var autoRecord: Bool
    var detector: DetectorConfig
    var retentionDays: Int
    var s3: S3Config?
    var speakerDetection: Bool = true
    var speakerDebugImages: Bool = false
    var speakerDebugRetentionHours: Double = 48
    var speakerOwnNames: String = ""
    var splitOnTitleChange: Bool = true
    /// «Записывать экран»: видео основного дисплея рядом со звуком (по умолчанию выключено).
    var recordScreen: Bool = false
    /// Папка записей, выбранная пользователем; nil — `<root>/recordings`.
    var recordingsFolder: URL? = nil
    /// Переключатель «Выгружать в S3».
    var s3Upload: Bool = true
    /// Выгружать только записи, начатые не раньше этого момента (пользователь отказался от прошлых); nil — все.
    var s3UploadSince: Date? = nil

    static func read() -> SettingsSnapshot {
        AppSettings.defaults.synchronize()   // подтянуть значения, записанные процессом настроек
        return SettingsSnapshot(autoRecord: AppSettings.autoRecord, detector: AppSettings.detectorConfig(),
                                retentionDays: AppSettings.retentionDays, s3: AppSettings.s3Config(), speakerDetection: AppSettings.speakerDetection,
                                speakerDebugImages: AppSettings.defaults.bool(forKey: Keys.speakerDebugImages),
                                speakerDebugRetentionHours: AppSettings.defaults.object(forKey: Keys.speakerDebugRetentionHours) as? Double ?? 48,
                                speakerOwnNames: AppSettings.defaults.string(forKey: Keys.speakerOwnNames) ?? "",
                                splitOnTitleChange: AppSettings.defaults.object(forKey: Keys.splitOnTitleChange) as? Bool ?? true,
                                recordScreen: AppSettings.defaults.bool(forKey: Keys.recordScreen),
                                recordingsFolder: AppSettings.customRecordingsFolder(),
                                s3Upload: AppSettings.s3UploadEnabled(),
                                s3UploadSince: AppSettings.s3UploadSince())
    }
}
