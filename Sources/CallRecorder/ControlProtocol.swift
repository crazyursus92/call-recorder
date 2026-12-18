import AppKit
import CaptureKit
import UploadKit

// Протокол между основным процессом и окном «Библиотека» (управление записью в его тулбаре).
// Команды идут окно → основной процесс, статус — основной процесс → окно; оба через DistributedNotificationCenter.

extension Notification.Name {
    /// Окно Библиотеки → основной процесс: команда (userInfo: cmd, value?, token).
    static let controlCommand = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.control.command")
    /// Основной процесс → окно Библиотеки: снимок состояния (userInfo: ControlStatus.dictionary()).
    static let controlStatus = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.control.status")
    /// Основной процесс → окно настроек: ход переноса записей (userInfo: state running|done, text).
    static let migrationReply = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.migration.reply")
    /// Основной процесс → окно настроек: состояние обновления (userInfo: UpdateStatus.dictionary()).
    static let updateStatus = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.update.status")
    /// Основной процесс → уже открытое окно настроек: показать вкладку «Обновления».
    static let showUpdatesTab = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.update.tab")
}

enum MigrationReply {
    static func post(state: String, text: String) {
        DistributedNotificationCenter.default().postNotificationName(
            .migrationReply, object: nil, userInfo: ["state": state, "text": text], deliverImmediately: true)
    }
}

enum ControlCommand: String, CaseIterable {
    case toggleRecording, splitRecording, setAutoRecord, retryUpload, openSettings, openFolder, requestStatus, restart
    /// Окно настроек: перенести записи из прежней папки.
    case migrateRecordings
    /// Окно «Библиотека»: в папке записей появилась запись из загруженного аудиофайла.
    case recordingImported
    /// Окно настроек: обновления.
    case checkForUpdates, installUpdate, requestUpdateStatus
}

/// Команда с проверкой токена: принимаются только команды от окна, запущенного этим процессом.
struct ControlMessage: Equatable {
    var command: ControlCommand
    var value: Bool?
    var id: String? = nil

    static let tokenEnv = "CALLRECORDER_CONTROL_TOKEN"

    func userInfo(token: String) -> [String: Any] {
        var d: [String: Any] = ["cmd": command.rawValue, "token": token]
        if let value { d["value"] = value }
        if let id { d["id"] = id }
        return d
    }

    static func parse(_ info: [AnyHashable: Any]?, expectedToken: String) -> ControlMessage? {
        guard let info, !expectedToken.isEmpty,
              let token = info["token"] as? String, token == expectedToken,
              let raw = info["cmd"] as? String, let cmd = ControlCommand(rawValue: raw) else { return nil }
        let value = info["value"] as? Bool
        if cmd == .setAutoRecord && value == nil { return nil }
        let id = info["id"] as? String
        if cmd == .recordingImported && !(id.map(RecordingStore.isRecordingId) ?? false) { return nil }
        return ControlMessage(command: cmd, value: value, id: id)
    }
}

/// Что умеет основной процесс по командам окна управления и сочетаниям клавиш.
@MainActor
protocol ControlActions: AnyObject {
    func toggleRecording()
    func splitRecording()
    func setAutoRecord(_ on: Bool)
    func retryUpload()
    func openSettings()
    func openFolder()
    func sendStatus()
    func restart()
    func migrateRecordings()
    func recordingImported(id: String)
    func checkForUpdates()
    func installUpdate()
    func sendUpdateStatus()
}

@MainActor
enum ControlRouter {
    static func route(_ m: ControlMessage, to a: ControlActions) {
        switch m.command {
        case .toggleRecording: a.toggleRecording()
        case .splitRecording: a.splitRecording()
        case .setAutoRecord: if let v = m.value { a.setAutoRecord(v) }
        case .retryUpload: a.retryUpload()
        case .openSettings: a.openSettings()
        case .openFolder: a.openFolder()
        case .requestStatus: break
        case .restart: a.restart()
        case .migrateRecordings: a.migrateRecordings()
        case .recordingImported: if let id = m.id { a.recordingImported(id: id) }
        case .checkForUpdates: a.checkForUpdates()
        case .installUpdate: a.installUpdate()
        case .requestUpdateStatus: a.sendUpdateStatus()
        }
        a.sendStatus()   // окно всегда получает свежий статус после команды
    }
}

/// Снимок состояния для окна управления. В userInfo только plist-типы.
struct ControlStatus: Equatable {
    enum Phase: String { case recovering, idle, recording, saving }

    var phase: Phase
    var autoRecord: Bool
    var source: String?          // кто записывается (имя приложения или «вручную»)
    var startedAt: Date?
    var error: String?
    var upload: String           // строка состояния очереди
    var canRetry: Bool
    var uploaded: [String]       // последние загруженные recording_id
    var hotkeys: Bool            // глобальные сочетания зарегистрированы
    var screenCaptureGranted: Bool?
    var supportsRestart: Bool
    var supportsSplit: Bool
    /// Значок не поместился в строку меню: библиотека подсказывает, как его вернуть.
    var menuIconHidden = false
    /// Запись упёрлась в это разрешение macOS (`microphone` или `systemAudio`).
    var permission: String?
    /// Разрешение уже выдано, но действует только после перезапуска приложения.
    var permissionNeedsRestart = false

    func dictionary() -> [String: Any] {
        var d: [String: Any] = ["phase": phase.rawValue, "auto": autoRecord, "upload": upload,
                                "canRetry": canRetry, "uploaded": uploaded, "hotkeys": hotkeys]
        if let source { d["source"] = source }
        if let startedAt { d["startedAt"] = startedAt.timeIntervalSince1970 }
        if let error { d["error"] = error }
        if let screenCaptureGranted { d["screenCaptureGranted"] = screenCaptureGranted }
        d["supportsRestart"] = supportsRestart
        d["supportsSplit"] = supportsSplit
        d["iconHidden"] = menuIconHidden
        if let permission { d["permission"] = permission }
        d["permissionNeedsRestart"] = permissionNeedsRestart
        return d
    }

    init(phase: Phase, autoRecord: Bool, source: String? = nil, startedAt: Date? = nil, error: String? = nil,
         upload: String = "", canRetry: Bool = false, uploaded: [String] = [], hotkeys: Bool = true,
         screenCaptureGranted: Bool? = nil, supportsRestart: Bool = true, supportsSplit: Bool = true) {
        self.phase = phase; self.autoRecord = autoRecord; self.source = source; self.startedAt = startedAt
        self.error = error; self.upload = upload; self.canRetry = canRetry; self.uploaded = uploaded
        self.hotkeys = hotkeys
        self.screenCaptureGranted = screenCaptureGranted
        self.supportsRestart = supportsRestart
        self.supportsSplit = supportsSplit
    }

    init?(dictionary d: [AnyHashable: Any]?) {
        guard let d, let raw = d["phase"] as? String, let phase = Phase(rawValue: raw) else { return nil }
        self.phase = phase
        autoRecord = d["auto"] as? Bool ?? false
        source = d["source"] as? String
        startedAt = (d["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
        error = d["error"] as? String
        upload = d["upload"] as? String ?? ""
        canRetry = d["canRetry"] as? Bool ?? false
        uploaded = d["uploaded"] as? [String] ?? []
        hotkeys = d["hotkeys"] as? Bool ?? false
        screenCaptureGranted = d["screenCaptureGranted"] as? Bool
        supportsRestart = d["supportsRestart"] as? Bool ?? false
        supportsSplit = d["supportsSplit"] as? Bool ?? false
        menuIconHidden = d["iconHidden"] as? Bool ?? false
        permission = (d["permission"] as? String).flatMap { CapturePermission(rawValue: $0)?.rawValue }
        permissionNeedsRestart = d["permissionNeedsRestart"] as? Bool ?? false
    }

    var isRecording: Bool { phase == .recording }

    /// Смена фазы (запись началась, закончилась, сохраняется) отправляется окну без паузы на объединение.
    static func sendsImmediately(sent: RecorderController.Phase?, now: RecorderController.Phase) -> Bool {
        sent != now
    }

    var canToggle: Bool { phase == .idle || phase == .recording }
    var canRestart: Bool { phase == .idle && supportsRestart }
    var canSplit: Bool { isRecording && supportsSplit }

    func statusText(now: Date = Date()) -> String {
        switch phase {
        case .recovering: return "Восстановление записей…"
        case .saving: return "Сохранение записи…"
        case .idle: return autoRecord ? "Ожидание звонка" : "Ожидание (автозапись выключена)"
        case .recording:
            let elapsed = max(0, Int(now.timeIntervalSince(startedAt ?? now)))
            let time = String(format: "%d:%02d", elapsed / 60, elapsed % 60)
            return "Запись: \(source ?? "вручную"), \(time)"
        }
    }

    /// Сборка из состояния контроллера.
    @MainActor
    static func make(from c: RecorderController, autoRecord: Bool, hotkeys: Bool) -> ControlStatus {
        let phase: Phase
        switch c.phase {
        case .recovering: phase = .recovering
        case .idle: phase = .idle
        case .recording: phase = .recording
        case .saving: phase = .saving
        }
        let items = c.uploadSnapshot()
        let (text, retry) = c.uploadDisabledReason.map { ($0, false) } ?? StatusMenu.uploadSummary(items)
        let done = items.filter { $0.state == .done }.suffix(3).map(\.recordingId)
        let source = c.session.map { $0.manual && $0.appName == "Вручную" ? "вручную" : $0.appName }
        var status = ControlStatus(phase: phase, autoRecord: autoRecord, source: source, startedAt: c.session?.startedAt,
                                   error: c.displayError, upload: text, canRetry: retry, uploaded: Array(done),
                                   hotkeys: hotkeys, screenCaptureGranted: c.screenCaptureGranted)
        status.permission = c.missingPermission?.rawValue
        status.permissionNeedsRestart = c.permissionNeedsRestart
        return status
    }
}

/// Видна ли кнопка статус-айтема: окно кнопки должно пересекать хотя бы один экран.
/// На Mac с вырезом и переполненной строкой меню система уводит айтем за экран (x≈-4000).
enum StatusItemVisibility {
    static func isOnScreen(itemFrame: NSRect?, screens: [NSRect]) -> Bool {
        guard let f = itemFrame, f.width >= 1, f.height >= 1 else { return false }
        return screens.contains { s in
            let i = s.intersection(f)
            return !i.isNull && i.width >= 1 && i.height >= 1
        }
    }

    static let hint = "Иконка не помещается в строку меню: ⌘-перетащите лишние иконки или нажмите ⌃⌥⌘M"
}
