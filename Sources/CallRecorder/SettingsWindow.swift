import AppKit
import DetectKit
import ServiceManagement
import SettingsBridge
import UniformTypeIdentifiers
import UploadKit

@MainActor
struct SettingsServices {
    var loadCredentials: () -> S3Credentials? = { nil }
    /// Ключи API разбора (Связка ключей): есть ли ключ и сохранение (пустой удаляет).
    var hasAnalysisKey: (String) -> Bool = { _ in false }
    var saveAnalysisKey: (String, String) throws -> Void = { _, _ in }
    var saveCredentials: (S3Credentials) throws -> Void = { _ in }
    var testS3: (S3Config, S3Credentials?) async throws -> Void = { _, _ in }
    var token: () throws -> String = { "" }
    var backupKey: () throws -> String = { "" }
    /// nil — человек передумал (закрыл выбор файла или окно ключа).
    var restoreVoices: () throws -> String? = { nil }
    var copy: (String) -> Void = { _ in }
    var permission: (SettingsPermission) -> SettingsAccess = { _ in .notDetermined }
    var requestPermission: (SettingsPermission) async -> Void = { _ in }
    var openPermission: (SettingsPermission) -> Void = { _ in }
    var loginEnabled: () -> Bool = { false }
    var setLogin: (Bool) throws -> Void = { _ in }
    var chooseApp: () -> URL? = { nil }
    var chooseFolder: (URL) -> URL? = { _ in nil }
    var confirmMigration: (Int, URL, URL) -> Bool = { _, _, _ in false }
    var confirmUpload: (Int) -> UploadChoice = { _ in .cancel }
    var appName: (String) -> String = { $0 }
    var changed: () -> Void = {}
    var send: (ControlCommand) -> Void = { _ in }
    var openModels: () -> Void = {}
    var models: (_ selected: String?) throws -> SettingsModelCatalog = { _ in SettingsModelCatalog() }

    enum UploadChoice { case all, new, cancel }

    static func live(root: URL) -> Self {
        var services = Self()
        services.loadCredentials = { CredentialStore.load() }
        services.saveCredentials = { try CredentialStore.save($0) }
        services.hasAnalysisKey = { AnalysisKeyStore.load($0) != nil }
        services.saveAnalysisKey = { try AnalysisKeyStore.save($1, account: $0) }
        services.testS3 = { config, credentials in
            let queue = UploadQueue(root: root, config: { credentials.map { (config, $0) } })
            try await queue.testConnection()
        }
        services.token = APITokenClipboard.token
        services.copy = { APITokenClipboard.copy($0) }
        services.backupKey = { BackupCrypto.text(of: try BackupKeyStore.loadOrCreate()) }
        services.restoreVoices = { try VoiceRestore.interactive(root: root) }
        services.permission = SettingsPermissionSystem.state
        services.requestPermission = SettingsPermissionSystem.request
        services.openPermission = SettingsPermissionSystem.open
        services.loginEnabled = { SMAppService.mainApp.status == .enabled }
        services.setLogin = { enabled in
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        }
        services.chooseApp = {
            let panel = NSOpenPanel()
            panel.title = "Добавить приложение для автозаписи"
            panel.prompt = "Добавить"
            panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
            panel.allowedContentTypes = [.applicationBundle]
            panel.treatsFilePackagesAsDirectories = false
            return panel.runModal() == .OK ? panel.url : nil
        }
        services.chooseFolder = { current in
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "Выбрать"
            panel.message = "Папка для новых записей"
            panel.directoryURL = current
            return panel.runModal() == .OK ? panel.url : nil
        }
        services.confirmMigration = { count, previous, current in
            let alert = NSAlert()
            alert.messageText = "Перенести \(RussianPlural.records(count))?"
            alert.informativeText = "Из «\(previous.path)» в «\(current.path)». "
                + "Каталоги записей переносятся целиком. Идущая запись и сохранение не затрагиваются, выгрузка в S3 продолжится из новой папки."
            alert.addButton(withTitle: "Перенести")
            alert.addButton(withTitle: "Отмена")
            return alert.runModal() == .alertFirstButtonReturn
        }
        services.confirmUpload = { count in
            let alert = NSAlert()
            alert.messageText = "Выгрузить \(RussianPlural.pastRecords(count))?"
            alert.informativeText = "Эти записи ещё не выгружены в S3. «Только новые» — прошлые останутся только на этом Mac."
            alert.addButton(withTitle: "Выгрузить")
            alert.addButton(withTitle: "Только новые")
            alert.addButton(withTitle: "Отмена")
            switch alert.runModal() {
            case .alertFirstButtonReturn: return .all
            case .alertSecondButtonReturn: return .new
            default: return .cancel
            }
        }
        services.appName = AutoRecordAppSelection.applicationName
        return services
    }
}

@MainActor
final class SettingsBridgeHost {
    private let preferences: AppPreferences
    private let services: SettingsServices
    private let root: URL
    private let folderLocked: Bool
    private let apps: AutoRecordAppSelection
    private var credentials: S3Credentials?
    private var state = SettingsState()
    private var dirty = false
    private var pending: DispatchWorkItem?
    var onEvent: ((SettingsEvent) -> Void)?
    var onTestCommand: ((ControlCommand) -> Void)?

    private static let preferenceKeys: [SettingsToggle: String] = [
        .split: Keys.splitOnTitleChange, .badge: Keys.showRecordingBadge, .autoRecord: Keys.autoRecord,
        .speakers: Keys.speakerDetection, .speakerDebug: Keys.speakerDebugImages,
        .acOnly: ProcessingPreferences.acOnly, .avoidRecording: ProcessingPreferences.avoidRecording,
        .api: Keys.apiEnabled, .urlCommands: Keys.urlCommands, .publicStatus: Keys.publicStatus,
        .updateAuto: Keys.updateAuto, .upload: Keys.s3Upload, .autoAnalysis: Keys.autoAnalysis,
        .recordScreen: Keys.recordScreen,
    ]

    /// Сервисы разбора, первый — по умолчанию (значения AnalysisService).
    static let analysisServices = AnalysisSettings.services.map(\.id)

    init(preferences: AppPreferences, services: SettingsServices, root: URL, folderLocked: Bool) {
        self.preferences = preferences
        self.services = services
        self.root = root
        self.folderLocked = folderLocked
        apps = AutoRecordAppSelection(preferences: preferences)
        credentials = services.loadCredentials()
        AppSettings.registerDefaults(preferences: preferences)
        for (toggle, key) in Self.preferenceKeys {
            let fallback = [SettingsToggle.acOnly, .avoidRecording, .updateAuto].contains(toggle)
            state.toggles[toggle] = preferences.object(forKey: key) as? Bool ?? fallback
        }
        state.toggles[.launch] = services.loginEnabled()
        state.startDelay = Self.slider(preferences.double(forKey: Keys.startDelay), range: 3...5, step: 1)
        state.stopDelay = Self.slider(preferences.double(forKey: Keys.stopDelay), range: 30...60, step: 5)
        state.retentionDays = min(365, max(0, preferences.integer(forKey: Keys.retentionDays)))
        state.exclusions = (preferences.stringArray(forKey: Keys.exclusions) ?? []).joined(separator: "\n")
        state.ownNames = preferences.string(forKey: Keys.speakerOwnNames) ?? ""
        state.analysisService = Self.analysisServices.contains(preferences.string(forKey: Keys.analysisService) ?? "")
            ? preferences.string(forKey: Keys.analysisService)! : Self.analysisServices[0]
        state.ollamaURL = preferences.string(forKey: AnalysisSettings.ollamaURLKey) ?? ""
        state.ollamaModel = preferences.string(forKey: AnalysisSettings.ollamaModelKey) ?? ""
        state.anthropicModel = preferences.string(forKey: AnalysisSettings.anthropicModelKey) ?? ""
        state.openAIModel = preferences.string(forKey: AnalysisSettings.openAIModelKey) ?? ""
        refreshAnalysisKeys()
        state.s3.endpoint = preferences.string(forKey: Keys.s3Endpoint) ?? ""
        state.s3.region = preferences.string(forKey: Keys.s3Region) ?? ""
        state.s3.bucket = preferences.string(forKey: Keys.s3Bucket) ?? ""
        state.s3.prefix = preferences.string(forKey: Keys.s3Prefix) ?? "calls"
        state.s3.pathStyle = preferences.bool(forKey: Keys.s3PathStyle)
        state.s3.accessKey = credentials?.accessKeyId ?? ""
        refreshS3()
        state.folderLocked = folderLocked
        refreshApps()
        refreshFolder()
        refreshModels()
        refreshPermissions()
        apiState(preferences.string(forKey: Keys.apiError) ?? "")
    }

    func handle(_ command: SettingsCommand) -> SettingsReply {
        var savedS3 = false
        switch command {
        case .connect: send(.requestUpdateStatus)
        case .flush: flush()
        case .refreshPermissions:
            refreshPermissions()
            state.toggles[.launch] = services.loginEnabled()
            refreshModels()
        case let .toggle(option, enabled): toggle(option, enabled: enabled)
        case let .startDelay(value):
            state.startDelay = Self.slider(value, range: 3...5, step: 1)
            write(state.startDelay, Keys.startDelay)
        case let .stopDelay(value):
            state.stopDelay = Self.slider(value, range: 30...60, step: 5)
            write(state.stopDelay, Keys.stopDelay)
        case let .retentionDays(days):
            state.retentionDays = min(365, max(0, days))
            write(state.retentionDays, Keys.retentionDays)
        case let .exclusions(text):
            let list = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            state.exclusions = text
            write(list, Keys.exclusions)
        case let .ownNames(text):
            state.ownNames = text
            write(text, Keys.speakerOwnNames)
        case let .analysisService(id):
            guard Self.analysisServices.contains(id) else { break }
            state.analysisService = id
            state.analysisNotice = nil
            write(id, Keys.analysisService)
        case let .ollamaURL(text):
            // Текст как есть: поле шлёт каждый символ. Пустой или неверный адрес при разборе заменяется адресом по умолчанию.
            state.ollamaURL = text
            state.analysisNotice = AnalysisSettings.normalizedOllamaURL(text) == nil
                ? SettingsNotice("Адрес Ollama должен начинаться с http:// или https://.", isError: true) : nil
            write(text, AnalysisSettings.ollamaURLKey)
        case let .ollamaModel(text):
            state.ollamaModel = text
            write(text, AnalysisSettings.ollamaModelKey)
        case let .analysisModel(service, model):
            switch service {
            case "anthropic-api":
                state.anthropicModel = model
                write(model, AnalysisSettings.anthropicModelKey)
            case "openai-api":
                state.openAIModel = model
                write(model, AnalysisSettings.openAIModelKey)
            default: break
            }
        case let .saveAnalysisKey(service, key):
            guard let account = AnalysisSettings.keyAccount(for: service) else { break }
            do {
                try services.saveAnalysisKey(account, key)
                let empty = key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                state.analysisNotice = SettingsNotice(empty ? "Ключ удалён." : "Ключ сохранён в Связке ключей.", isError: false)
            } catch {
                state.analysisNotice = SettingsNotice(error.localizedDescription, isError: true)
            }
            refreshAnalysisKeys()
        case let .enableApp(id, enabled):
            if apps.choices.contains(id) {
                apps.setEnabled(enabled, id: id)
                changed()
                refreshApps()
            }
        case .addApp:
            if let url = services.chooseApp() {
                do {
                    try apps.addApplication(at: url)
                    state.appsNotice = nil
                    changed()
                    refreshApps()
                } catch {
                    state.appsNotice = SettingsNotice(error.localizedDescription, isError: true)
                }
            }
        case let .removeApp(id):
            if apps.choices.contains(id), !DetectorConfig.defaultAllowedApps.contains(id) {
                apps.remove(id: id)
                changed()
                refreshApps()
            }
        case let .selectModel(id):
            do {
                guard state.models.contains(where: { $0.id == id }) else { break }
                let catalog = try services.models(id)
                state.selectedModel = catalog.selected
                state.models = catalog.choices
                state.processingNotice = nil
                changed()
            } catch {
                state.processingNotice = SettingsNotice(error.localizedDescription, isError: true)
            }
        case .openModels:
            flush()
            services.openModels()
        case .chooseFolder:
            if !folderLocked, !state.migrating, let url = services.chooseFolder(currentFolder) { applyFolder(url) }
        case .defaultFolder:
            if !folderLocked, !state.migrating { applyFolder(defaultFolder) }
        case .migrate: migrate()
        case let .saveS3(fields, secret, test): savedS3 = saveS3(fields, secret: secret, test: test)
        case .copyToken: copyToken()
        case .copyBackupKey: copyBackupKey()
        case .restoreVoices: restoreVoices()
        case let .requestPermission(permission): requestPermission(permission)
        case let .openPermission(permission): services.openPermission(permission)
        case .checkUpdates:
            if state.update.enabled, !state.update.busy { send(.checkForUpdates) }
        case .installUpdate:
            if state.update.canInstall {
                state.update.canInstall = false
                send(.installUpdate)
            }
        }
        return SettingsReply(state: state, savedS3: savedS3)
    }

    private func write(_ value: Any, _ key: String) {
        preferences.set(value, forKey: key)
        changed()
    }

    private func changed() {
        dirty = true
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    func flush() {
        pending?.cancel()
        pending = nil
        guard dirty else { return }
        dirty = false
        preferences.synchronize()
        services.changed()
    }

    private func send(_ command: ControlCommand) {
        flush()
        services.send(command)
        if let onTestCommand { DispatchQueue.main.async { onTestCommand(command) } }
    }

    private func toggle(_ option: SettingsToggle, enabled: Bool) {
        guard state.toggles[option] != enabled else { return }
        switch option {
        case .launch:
            do {
                try services.setLogin(enabled)
                state.recordingNotice = nil
            } catch {
                state.recordingNotice = SettingsNotice("Не удалось изменить автозапуск: \(error.localizedDescription)", isError: true)
            }
            let actual = services.loginEnabled()
            state.toggles[option] = actual
            write(actual, Keys.launchAtLogin)
            return
        case .upload where enabled:
            let count = RecordingStore.pendingUploadCount(recordings: currentFolder)
            var since = 0.0
            if count > 0 {
                switch services.confirmUpload(count) {
                case .cancel: return
                case .all: break
                case .new: since = Date().timeIntervalSince1970
                }
            }
            write(since, Keys.s3UploadSince)
        case .api:
            write("", Keys.apiError)
            state.apiNotice = nil
        default: break
        }
        if let key = Self.preferenceKeys[option] { write(enabled, key) }
        state.toggles[option] = enabled
        if option == .upload { refreshS3() }
    }

    private func refreshAnalysisKeys() {
        for (id, _) in AnalysisSettings.services {
            guard let account = AnalysisSettings.keyAccount(for: id) else { continue }
            state.analysisKeys[id] = services.hasAnalysisKey(account)
        }
    }

    private func refreshApps() {
        let enabled = Set(apps.allowed)
        state.apps = apps.choices.map { id in
            SettingsAppChoice(id: id, title: services.appName(id),
                              isBuiltIn: DetectorConfig.defaultAllowedApps.contains(id), isEnabled: enabled.contains(id))
        }
    }

    private func refreshModels() {
        do {
            let catalog = try services.models(nil)
            state.selectedModel = catalog.selected
            state.models = catalog.choices
        } catch {
            state.processingNotice = SettingsNotice(error.localizedDescription, isError: true)
        }
    }

    private var defaultFolder: URL { root.appendingPathComponent("recordings", isDirectory: true) }

    private var currentFolder: URL {
        guard !folderLocked, let path = preferences.string(forKey: Keys.recordingsFolder)?
            .trimmingCharacters(in: .whitespaces), !path.isEmpty else { return defaultFolder }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    }

    private var previousFolder: URL? {
        guard !folderLocked, let path = preferences.string(forKey: Keys.recordingsFolderPrevious), !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        return url.path == currentFolder.standardizedFileURL.path ? nil : url
    }

    private func refreshFolder() {
        state.folder = currentFolder.path
        state.hasCustomFolder = currentFolder.standardizedFileURL.path != defaultFolder.standardizedFileURL.path
        state.migrationCount = previousFolder.map { RecordingMigration.candidates(in: $0).count } ?? 0
        if let problem = AppSettings.recordingsFolderProblem(currentFolder, isCustom: state.hasCustomFolder) {
            state.folderNotice = SettingsNotice(problem, isError: true)
        }
    }

    private func applyFolder(_ new: URL) {
        switch FolderChoice.check(new: new, current: currentFolder, dataRoot: root, defaultFolder: defaultFolder) {
        case .same: return
        case .invalid(let text):
            state.folderNotice = SettingsNotice(text, isError: true)
        case let .ok(target, isDefault):
            if let problem = AppSettings.recordingsFolderProblem(target, isCustom: !isDefault) {
                state.folderNotice = SettingsNotice(problem, isError: true)
                return
            }
            if !RecordingMigration.candidates(in: currentFolder).isEmpty {
                write(currentFolder.path, Keys.recordingsFolderPrevious)
            }
            write(isDefault ? "" : target.path, Keys.recordingsFolder)
            flush()
            state.folderNotice = SettingsNotice("Новые записи будут сохраняться в эту папку.")
            refreshFolder()
        }
    }

    private func migrate() {
        guard !state.migrating, let previousFolder else { return }
        let count = RecordingMigration.candidates(in: previousFolder).count
        guard count > 0, services.confirmMigration(count, previousFolder, currentFolder) else {
            refreshFolder()
            return
        }
        state.migrating = true
        state.folderNotice = SettingsNotice("Переношу записи…")
        send(.migrateRecordings)
    }

    func migrationReply(phase: String?, text: String?) {
        preferences.synchronize()
        state.migrating = phase != "done"
        if let text { state.folderNotice = SettingsNotice(text, isError: phase == "done" && text.contains("ошибки")) }
        refreshFolder()
        emit()
    }

    private func refreshS3() {
        state.hasS3Secret = credentials != nil
        state.uploadNeedsConfiguration = state.toggles[.upload] == true
            && (state.s3.endpoint.isEmpty || state.s3.bucket.isEmpty || credentials == nil)
    }

    private func saveS3(_ fields: SettingsS3Fields, secret: String, test: Bool) -> Bool {
        guard !state.testingS3 else { return false }
        let endpoint = fields.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: endpoint), url.scheme != nil, url.host != nil else {
            state.s3Notice = SettingsNotice("Неверный эндпойнт: нужен адрес вида https://host[:порт].", isError: true)
            return false
        }
        var normalized = fields
        normalized.endpoint = url.absoluteString
        normalized.region = fields.region.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.region.isEmpty { normalized.region = "us-east-1" }
        normalized.bucket = fields.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.prefix = fields.prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalized.prefix.hasSuffix("/") { normalized.prefix.removeLast() }
        normalized.accessKey = fields.accessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = S3Config(endpoint: url, region: normalized.region, bucket: normalized.bucket,
                              prefix: normalized.prefix, pathStyle: normalized.pathStyle)
        if let error = S3Config.validate(config) {
            state.s3Notice = SettingsNotice(error, isError: true)
            return false
        }
        let value = secret.isEmpty ? credentials?.secretAccessKey ?? "" : secret
        if !secret.isEmpty && normalized.accessKey.isEmpty {
            state.s3Notice = SettingsNotice("Укажите Access Key ID.", isError: true)
            return false
        }
        if !normalized.accessKey.isEmpty, !value.isEmpty {
            let new = S3Credentials(accessKeyId: normalized.accessKey, secretAccessKey: value)
            do {
                try services.saveCredentials(new)
                credentials = new
            } catch {
                state.s3Notice = SettingsNotice("Не удалось сохранить ключи: \(Self.redact(error, secret: value))", isError: true)
                return false
            }
        }
        normalized.accessKey = credentials?.accessKeyId ?? ""
        write(normalized.endpoint, Keys.s3Endpoint)
        write(normalized.region, Keys.s3Region)
        write(normalized.bucket, Keys.s3Bucket)
        write(normalized.prefix, Keys.s3Prefix)
        write(normalized.pathStyle, Keys.s3PathStyle)
        state.s3 = normalized
        refreshS3()
        state.s3Notice = SettingsNotice("Сохранено")
        if test {
            state.testingS3 = true
            let current = credentials
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await services.testS3(config, current)
                    state.s3Notice = SettingsNotice("Подключение работает")
                } catch {
                    state.s3Notice = SettingsNotice("Ошибка: \(Self.redact(error, secret: current?.secretAccessKey ?? ""))", isError: true)
                }
                state.testingS3 = false
                emit()
            }
        }
        return true
    }

    private func copyBackupKey() {
        do {
            services.copy(try services.backupKey())
            state.backupNotice = SettingsNotice("Ключ скопирован. Сохраните его в менеджере паролей.")
        } catch {
            let details = PublicStatusFormat.sanitize(error.localizedDescription) ?? "ошибка"
            state.backupNotice = SettingsNotice("Не удалось получить ключ: \(details)", isError: true)
        }
    }

    private func restoreVoices() {
        do {
            guard let text = try services.restoreVoices() else { return }
            state.backupNotice = SettingsNotice(text)
        } catch {
            let details = PublicStatusFormat.sanitize(error.localizedDescription) ?? "ошибка"
            state.backupNotice = SettingsNotice("Не удалось восстановить: \(details)", isError: true)
        }
    }

    private func copyToken() {
        guard state.toggles[.api] == true else { return }
        do {
            services.copy(try services.token())
            state.apiNotice = SettingsNotice("Токен скопирован.")
        } catch {
            let details = PublicStatusFormat.sanitize(error.localizedDescription) ?? "ошибка"
            state.apiNotice = SettingsNotice("Не удалось получить токен: \(details)", isError: true)
        }
    }

    func apiState(_ error: String) {
        guard state.toggles[.api] == true else { return }
        state.apiNotice = error.isEmpty ? nil : SettingsNotice(error, isError: true)
        emit()
    }

    private func refreshPermissions() {
        state.permissions = Dictionary(uniqueKeysWithValues: SettingsPermission.allCases.map { ($0, services.permission($0)) })
    }

    private func requestPermission(_ permission: SettingsPermission) {
        if permission == .screen { state.screenRestartHint = true }
        Task { [weak self] in
            guard let self else { return }
            await services.requestPermission(permission)
            refreshPermissions()
            emit()
        }
    }

    func updateStatus(_ status: UpdateStatus) {
        state.update = status.settingsUpdate
        emit()
    }

    func showUpdates() { onEvent?(.showUpdates) }
    func showS3() { onEvent?(.showS3) }

    private func emit() { onEvent?(.state(state)) }

    private static func redact(_ error: Error, secret: String) -> String {
        let message = error.localizedDescription
        return secret.isEmpty ? message : message.replacingOccurrences(of: secret, with: "•••")
    }

    private static func slider(_ value: Double, range: ClosedRange<Double>, step: Double) -> Double {
        guard value.isFinite else { return range.lowerBound }
        let bounded = min(range.upperBound, max(range.lowerBound, value))
        return range.lowerBound + ((bounded - range.lowerBound) / step).rounded() * step
    }
}
/// Онбординг первого запуска: объяснение + права.
@MainActor
final class OnboardingContent: NSObject {
    private let openSettings: () -> Void
    private let done: () -> Void
    private var panel: PermissionsPanel?
    private let permissionState: (SettingsPermission) -> SettingsAccess
    private let W: CGFloat = 520

    init(openSettings: @escaping () -> Void, done: @escaping () -> Void,
         permissionState: @escaping (SettingsPermission) -> SettingsAccess = SettingsPermissionSystem.state) {
        self.openSettings = openSettings
        self.done = done
        self.permissionState = permissionState
    }

    func makeView() -> NSView {
        let p = PermissionsPanel(width: W, state: permissionState)
        panel = p
        let doneButton = UI.button("Готово", self, #selector(doneAction))
        doneButton.keyEquivalent = "\r"
        let steps = [
            "Приложение живёт в строке меню (иконка микрофона). Оно записывает две дорожки: ваш микрофон и системный звук, затем загружает файлы в ваше S3-хранилище. Пока вы сами не включили запись или автозапись, ничего не записывается. Во время записи в меню горит красная точка, а у края экрана — плашка записи (⌃⌥⌘H скрывает её).",
        ]
        let help = [
            "1. Нажмите «Запросить» у микрофона и системного звука и подтвердите системные диалоги.",
            "2. Если запрос не появился: Системные настройки → Конфиденциальность и безопасность → Микрофон / Запись экрана и системного звука → включите CallRecorder.",
            "3. Укажите S3 в «Настройки…» и включите «Автозапись» в меню. По умолчанию она действует только для Телемоста и Zoom; список — в разделе «Автозапись».",
            "Участников звонка о записи предупреждаете вы.",
        ]
        var views: [NSView] = [UI.label("Запись звонков", size: 18)]
        views += steps.map { UI.label($0, wrap: true, width: W) }
        views.append(UI.label("Выдайте права:", size: 15))
        views.append(p.view)
        views += help.map { UI.label($0, size: 12, wrap: true, width: W) }
        views.append(UI.hstack([UI.button("Настройки S3…", self, #selector(settingsAction)), NSView(), doneButton]))
        let stack = UI.vstack(views, spacing: 12)
        let root = UI.padded(stack)
        root.frame = NSRect(x: 0, y: 0, width: W + 40, height: 620)
        return root
    }

    @objc private func doneAction() { done() }
    @objc private func settingsAction() { openSettings() }
}

/// Проверка выбранной папки записей (без побочных эффектов).
enum FolderChoice: Equatable {
    case same
    case invalid(String)
    case ok(URL, isDefault: Bool)

    static func check(new: URL, current: URL, dataRoot: URL, defaultFolder: URL) -> FolderChoice {
        let n = new.standardizedFileURL.resolvingSymlinksInPath().path
        let c = current.standardizedFileURL.resolvingSymlinksInPath().path
        let root = dataRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let def = defaultFolder.standardizedFileURL.resolvingSymlinksInPath().path
        if n == c { return .same }
        if n == def { return .ok(defaultFolder, isDefault: true) }
        func inside(_ a: String, _ b: String) -> Bool { a.hasPrefix(b.hasSuffix("/") ? b : b + "/") }
        // Вложенные папки ломают перенос (каталог переносился бы в самого себя).
        if inside(n, c) || inside(c, n) { return .invalid("Новая папка не должна быть внутри текущей или содержать её.") }
        // Служебные файлы приложения (очередь, статус) не смешиваем с записями.
        if n == root || inside(n, root) || inside(root, n) {
            return .invalid("Выберите папку вне служебной папки приложения (\(root)).")
        }
        return .ok(URL(fileURLWithPath: n, isDirectory: true), isDefault: false)
    }
}

enum RussianPlural {
    static func form(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let m10 = n % 10, m100 = n % 100
        if m10 == 1 && m100 != 11 { return one }
        if (2...4).contains(m10) && !(12...14).contains(m100) { return few }
        return many
    }
    static func records(_ n: Int) -> String { "\(n) \(form(n, "запись", "записи", "записей"))" }
    static func pastRecords(_ n: Int) -> String { "\(n) \(form(n, "прошлую запись", "прошлые записи", "прошлых записей"))" }
}
