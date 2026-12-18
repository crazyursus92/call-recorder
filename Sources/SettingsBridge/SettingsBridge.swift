import Foundation

// Ответ принадлежит вызывающей стороне, которая освобождает его через free().
public typealias SettingsEventCallback = @convention(c) (UnsafePointer<CChar>) -> Void
public typealias SettingsCall = @convention(c) (UnsafePointer<CChar>, SettingsEventCallback?) -> UnsafeMutablePointer<CChar>?

public enum SettingsToggle: String, Codable, Hashable, CaseIterable {
    case split, badge, launch, autoRecord, speakers, speakerDebug, acOnly, avoidRecording
    case api, urlCommands, publicStatus, updateAuto, upload, autoAnalysis, recordScreen
}

public enum SettingsPermission: String, Codable, CaseIterable {
    case microphone, systemAudio, accessibility, screen
}

public enum SettingsAccess: String, Codable {
    case granted, denied, notDetermined, unknown

    public var title: String {
        switch self {
        case .granted: return "Выдано"
        case .denied: return "Отклонено"
        case .notDetermined: return "Не запрошено"
        case .unknown: return "Статус неизвестен"
        }
    }

    public var canRequest: Bool { self == .notDetermined || self == .unknown }
}

public struct SettingsAppChoice: Codable, Identifiable {
    public var id: String
    public var title: String
    public var isBuiltIn: Bool
    public var isEnabled: Bool

    public init(id: String, title: String, isBuiltIn: Bool, isEnabled: Bool) {
        self.id = id
        self.title = title
        self.isBuiltIn = isBuiltIn
        self.isEnabled = isEnabled
    }
}

public struct SettingsModelChoice: Codable, Identifiable {
    public var id: String
    public var title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public struct SettingsS3Fields: Codable {
    public var endpoint = ""
    public var region = ""
    public var bucket = ""
    public var prefix = "calls"
    public var pathStyle = true
    public var accessKey = ""

    public init() {}
}

public struct SettingsNotice: Codable {
    public var text: String
    public var isError: Bool

    public init(_ text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }
}

public struct SettingsUpdate: Codable {
    public var enabled = true
    public var version = ""
    public var lastCheck: Date?
    public var text = ""
    public var newVersion: String?
    public var notes = ""
    public var warning: String?
    public var error: String?
    public var busy = false
    public var canInstall = false

    public init() {}
}

public struct SettingsState: Codable {
    public var toggles: [SettingsToggle: Bool] = [:]
    public var startDelay = 4.0
    public var stopDelay = 45.0
    public var retentionDays = 7
    public var exclusions = ""
    public var ownNames = ""
    public var apps: [SettingsAppChoice] = []
    public var models: [SettingsModelChoice] = []
    public var selectedModel = ""
    public var analysisService = "claude-code"
    /// Как ввёл человек; пустое — значение по умолчанию (подсказка в поле).
    public var ollamaURL = ""
    public var ollamaModel = ""
    public var anthropicModel = ""
    public var openAIModel = ""
    /// Есть ли ключ в Связке ключей: id сервиса → да/нет. Сам ключ в окно не передаётся.
    public var analysisKeys: [String: Bool] = [:]
    public var analysisNotice: SettingsNotice?
    public var folder = ""
    public var hasCustomFolder = false
    public var folderLocked = false
    public var migrationCount = 0
    public var migrating = false
    public var s3 = SettingsS3Fields()
    public var hasS3Secret = false
    public var uploadNeedsConfiguration = false
    public var testingS3 = false
    public var permissions: [SettingsPermission: SettingsAccess] = [:]
    public var screenRestartHint = false
    public var update = SettingsUpdate()
    public var recordingNotice: SettingsNotice?
    public var appsNotice: SettingsNotice?
    public var processingNotice: SettingsNotice?
    public var folderNotice: SettingsNotice?
    public var s3Notice: SettingsNotice?
    public var apiNotice: SettingsNotice?
    public var backupNotice: SettingsNotice?

    public init() {}
}

public enum SettingsCommand: Codable {
    case connect, refreshPermissions, flush
    case toggle(SettingsToggle, Bool)
    case startDelay(Double), stopDelay(Double), retentionDays(Int)
    case exclusions(String), ownNames(String)
    case enableApp(String, Bool), addApp, removeApp(String)
    case selectModel(String), openModels
    /// Сервис разбора (id из AnalysisSettings.services), адрес и модель Ollama, модели API, ключ API (пустой удаляет).
    case analysisService(String)
    case ollamaURL(String), ollamaModel(String), analysisModel(service: String, model: String)
    case saveAnalysisKey(service: String, key: String)
    case chooseFolder, defaultFolder, migrate
    case saveS3(SettingsS3Fields, secret: String, test: Bool)
    case copyToken
    /// Резервная копия людей и голосов: ключ шифрования в буфер обмена, восстановление из файла.
    case copyBackupKey, restoreVoices
    case requestPermission(SettingsPermission), openPermission(SettingsPermission)
    case checkUpdates, installUpdate
}

public struct SettingsReply: Codable {
    public var state: SettingsState
    public var savedS3: Bool

    public init(state: SettingsState, savedS3: Bool = false) {
        self.state = state
        self.savedS3 = savedS3
    }
}

public enum SettingsEvent: Codable {
    case state(SettingsState)
    case showUpdates, showS3
}

public typealias SettingsCatalogCall = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?

public struct SettingsModelRequest: Codable {
    public var root: URL
    public var select: String?

    public init(root: URL, select: String?) {
        self.root = root
        self.select = select
    }
}

public struct SettingsModelCatalog: Codable {
    public var selected = ""
    public var choices: [SettingsModelChoice] = []
    public var error: String?

    public init() {}
}
