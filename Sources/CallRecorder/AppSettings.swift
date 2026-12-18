import Foundation
import SettingsBridge
import DetectKit
import UploadKit

/// Ключи UserDefaults из контракта.
enum Keys {
    static let autoRecord = "autoRecord"
    static let splitOnTitleChange = "splitOnTitleChange"
    static let speakerDetection = "speakerDetection"
    /// Записывать экран вместе со звуком (screen.mov в папке записи).
    static let recordScreen = "recordScreen"
    static let speakerDebugImages = "speakerDebugImages"
    static let speakerDebugRetentionHours = "speakerDebugRetentionHours"
    static let speakerOwnNames = "speakerOwnNames"
    static let autoRecordApps = "autoRecordApps"
    static let autoRecordAppChoices = "autoRecordAppChoices"
    static let startDelay = "startDelay"
    static let stopDelay = "stopDelay"
    static let exclusions = "exclusions"
    static let retentionDays = "retentionDays"
    static let launchAtLogin = "launchAtLogin"
    static let s3Endpoint = "s3Endpoint"
    static let s3Region = "s3Region"
    static let s3Bucket = "s3Bucket"
    static let s3Prefix = "s3Prefix"
    static let s3PathStyle = "s3PathStyle"
    static let onboardingDone = "onboardingDone"
    static let updateAuto = "updateAuto"
    static let updateLastCheck = "updateLastCheck"
    /// Разбор после расшифровки и его сервис (общий с листом «Разобрать»); см. AutoAnalysis.
    static let autoAnalysis = AnalysisSettings.enabledKey
    static let analysisService = AnalysisSettings.serviceKey
    // Плашка записи (не из контракта, только приложение).
    static let showRecordingBadge = "showRecordingBadge"
    static let badgeEdge = "badgeEdge"
    static let badgeOffset = "badgeOffset"
    /// Публичный статус для виджетов (<root>/public), только приложение.
    static let publicStatus = "publicStatus"
    /// Управление ссылками callrecorder:// (виджеты), только приложение.
    static let urlCommands = "urlCommands"
    /// API на 127.0.0.1 (docs/MCP-API.md) и текст последней ошибки его включения.
    static let apiEnabled = "apiEnabled"
    static let apiPort = "apiPort"
    static let apiError = "apiError"
    /// Папка записей (путь; пусто — по умолчанию `<root>/recordings`).
    static let recordingsFolder = "recordingsFolder"
    /// Прежняя папка записей: откуда кнопка «Перенести существующие записи» переносит каталоги.
    static let recordingsFolderPrevious = "recordingsFolderPrevious"
    /// «Выгружать в S3». Значение по умолчанию записывается при первом запуске (см. migrateUploadDefault).
    static let s3Upload = "s3Upload"
    /// Время (с 1970), раньше которого начатые записи не выгружаются; 0 — выгружать все.
    static let s3UploadSince = "s3UploadSince"
}

enum AppSettings {
    private static let diagnosticDefaults = DiagnosticPreferences(values: [Keys.autoRecord: true, Keys.onboardingDone: true])
    static var defaults: AppPreferences { DiagnosticIsolation.isActive ? diagnosticDefaults : UserDefaults.standard }

    /// Корень данных: $CALLRECORDER_HOME, иначе Application Support/CallRecorder.
    static var dataRoot: URL {
        if let raw = getenv("CALLRECORDER_HOME") {
            let path = String(cString: raw)
            if !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CallRecorder", isDirectory: true)
    }

    /// Переменная окружения задаёт корень данных целиком (тесты, диагностика) — она главнее настройки папки.
    static var homeOverridden: Bool {
        guard let raw = getenv("CALLRECORDER_HOME") else { return false }
        return !String(cString: raw).isEmpty
    }

    static var defaultRecordingsFolder: URL { dataRoot.appendingPathComponent("recordings", isDirectory: true) }

    /// Папка, выбранная пользователем; nil — по умолчанию (или CALLRECORDER_HOME).
    static func customRecordingsFolder(preferences: AppPreferences? = nil, overridden: Bool = homeOverridden) -> URL? {
        guard !overridden else { return nil }
        let raw = ((preferences ?? defaults).string(forKey: Keys.recordingsFolder) ?? "").trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return nil }
        let url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        return url.path == defaultRecordingsFolder.standardizedFileURL.path ? nil : url
    }

    static func recordingsFolder(preferences: AppPreferences? = nil, overridden: Bool = homeOverridden) -> URL {
        customRecordingsFolder(preferences: preferences, overridden: overridden) ?? defaultRecordingsFolder
    }

    /// Прежняя папка, если она отличается от текущей.
    static func previousRecordingsFolder(preferences: AppPreferences? = nil, overridden: Bool = homeOverridden) -> URL? {
        let d = preferences ?? defaults
        guard !overridden, let raw = d.string(forKey: Keys.recordingsFolderPrevious), !raw.isEmpty else { return nil }
        let url = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        return url.path == recordingsFolder(preferences: d, overridden: overridden).standardizedFileURL.path ? nil : url
    }

    /// Проблема с папкой записей (текст для меню и статуса) или nil. Папку по умолчанию создаём сами,
    /// выбранную пользователем — нет: отключённый диск не должен молча превратиться в пустую папку.
    static func recordingsFolderProblem(_ url: URL, isCustom: Bool) -> String? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: url.path, isDirectory: &isDir) {
            if !isCustom, (try? fm.createDirectory(at: url, withIntermediateDirectories: true)) != nil { return nil }
            return "Папка записей недоступна: \(url.path). Подключите диск или выберите папку в «Настройки…»."
        }
        if !isDir.boolValue { return "Папка записей — не каталог: \(url.path). Выберите папку в «Настройки…»." }
        if !fm.isWritableFile(atPath: url.path) {
            return "Нет права записи в папку записей: \(url.path). Выберите другую папку в «Настройки…»."
        }
        return nil
    }

    /// «Выгружать в S3» (до первой миграции — выключено).
    static func s3UploadEnabled(preferences: AppPreferences? = nil) -> Bool {
        (preferences ?? defaults).object(forKey: Keys.s3Upload) as? Bool ?? false
    }

    static func s3UploadSince(preferences: AppPreferences? = nil) -> Date? {
        let t = (preferences ?? defaults).double(forKey: Keys.s3UploadSince)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// Первый запуск версии с переключателем: включён, если S3 уже настроен (у текущего пользователя выгрузка
    /// не пропадает), выключен у нового пользователя без ключей. Явный выбор пользователя не трогаем.
    static func migrateUploadDefault(preferences: AppPreferences? = nil, configured: Bool) {
        let d = preferences ?? defaults
        guard d.object(forKey: Keys.s3Upload) == nil else { return }
        d.set(configured, forKey: Keys.s3Upload)
    }

    static func registerDefaults(preferences: AppPreferences? = nil) {
        let defaults = preferences ?? self.defaults
        defaults.register(defaults: [
            Keys.autoRecord: false,
            Keys.splitOnTitleChange: true,
            Keys.speakerDetection: true,
            Keys.recordScreen: false,
            Keys.speakerDebugImages: false,
            Keys.speakerDebugRetentionHours: 48.0,
            Keys.speakerOwnNames: "",
            Keys.autoRecordApps: DetectorConfig.defaultAllowedApps,
            Keys.startDelay: 4.0,
            Keys.stopDelay: 45.0,
            Keys.exclusions: [String](),
            Keys.retentionDays: 7,
            Keys.launchAtLogin: false,
            Keys.s3Endpoint: "",
            Keys.s3Region: "",
            Keys.s3Bucket: "",
            Keys.s3Prefix: "calls",
            Keys.s3PathStyle: true,
            Keys.onboardingDone: false,
            Keys.showRecordingBadge: true,
            Keys.badgeEdge: BadgeEdge.right.rawValue,
            Keys.badgeOffset: BadgePlacement.defaultFraction,
            Keys.publicStatus: true,
            Keys.urlCommands: true,
            Keys.apiEnabled: false,
            Keys.apiPort: 8799,
        ])
    }

    static var autoRecord: Bool {
        get { defaults.bool(forKey: Keys.autoRecord) }
        set { defaults.set(newValue, forKey: Keys.autoRecord) }
    }

    static var speakerDetection: Bool { defaults.object(forKey: Keys.speakerDetection) as? Bool ?? true }
    static var retentionDays: Int { max(0, defaults.integer(forKey: Keys.retentionDays)) }

    static func allowedApps(in preferences: AppPreferences) -> [String] {
        preferences.stringArray(forKey: Keys.autoRecordApps) ?? DetectorConfig.defaultAllowedApps
    }

    static func detectorConfig(preferences: AppPreferences? = nil) -> DetectorConfig {
        let defaults = preferences ?? self.defaults
        var c = DetectorConfig()
        c.allowedApps = allowedApps(in: defaults)
        c.startDelay = defaults.double(forKey: Keys.startDelay)
        c.stopDelay = defaults.double(forKey: Keys.stopDelay)
        c.exclusions = (defaults.stringArray(forKey: Keys.exclusions) ?? [])
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return c
    }

    /// Конфиг S3 из настроек; nil, пока эндпойнт/бакет не заполнены.
    static func s3Config() -> S3Config? {
        let endpoint = (defaults.string(forKey: Keys.s3Endpoint) ?? "").trimmingCharacters(in: .whitespaces)
        let bucket = (defaults.string(forKey: Keys.s3Bucket) ?? "").trimmingCharacters(in: .whitespaces)
        guard !endpoint.isEmpty, !bucket.isEmpty, let url = URL(string: endpoint),
              url.scheme != nil, url.host != nil else { return nil }
        var region = (defaults.string(forKey: Keys.s3Region) ?? "").trimmingCharacters(in: .whitespaces)
        if region.isEmpty { region = "us-east-1" }
        var prefix = (defaults.string(forKey: Keys.s3Prefix) ?? "calls").trimmingCharacters(in: .whitespaces)
        while prefix.hasPrefix("/") { prefix.removeFirst() }
        while prefix.hasSuffix("/") { prefix.removeLast() }
        return S3Config(endpoint: url, region: region, bucket: bucket, prefix: prefix,
                        pathStyle: defaults.bool(forKey: Keys.s3PathStyle))
    }
}

/// Кеш кредов: Keychain читаем один раз, а не при каждом обращении очереди.
final class ConfigProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: S3Credentials?
    private var loaded = false

    func currentCredentials() -> S3Credentials? {
        guard !DiagnosticIsolation.isActive else { return nil }
        lock.lock(); defer { lock.unlock() }
        if !loaded { cached = CredentialStore.load(); loaded = true }
        return cached
    }

    func invalidate() { lock.lock(); loaded = false; cached = nil; lock.unlock() }

    func current() -> (S3Config, S3Credentials)? {
        guard !DiagnosticIsolation.isActive else { return nil }
        guard let cfg = AppSettings.s3Config() else { return nil }
        lock.lock(); defer { lock.unlock() }
        if !loaded { cached = CredentialStore.load(); loaded = true }
        guard let creds = cached else { return nil }
        return (cfg, creds)
    }
}
