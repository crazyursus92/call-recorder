import AppKit
import SettingsBridge
import UploadKit

/// SwiftUI грузится только в процессе окна через dlopen.
enum LibraryLoader {
    static func run(arguments: [String]) -> Int32 {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let adjacent = executable.deletingLastPathComponent()
        let candidates = [adjacent.deletingLastPathComponent().appendingPathComponent("Frameworks/libLibraryRuntime.dylib"),
                          adjacent.appendingPathComponent("libLibraryRuntime.dylib")]
        guard let library = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let handle = dlopen(library.path, RTLD_NOW | RTLD_LOCAL),
              let data = try? JSONEncoder().encode(arguments) else {
            return loadFailure()
        }
        let json = String(decoding: data, as: UTF8.self)
        if arguments.first == WindowProcess.settingsArg {
            guard let entry = dlsym(handle, "callrecRunSettings"),
                  let models = dlsym(handle, "callrecSettingsModels") else { return loadFailure() }
            typealias Entry = @convention(c) (UnsafePointer<CChar>, SettingsCall) -> Int32
            let run = unsafeBitCast(entry, to: Entry.self)
            let catalog = unsafeBitCast(models, to: SettingsCatalogCall.self)
            return MainActor.assumeIsolated {
                SettingsWindowProcess.run(arguments: arguments, models: catalog) { call in
                    json.withCString { run($0, call) }
                }
            }
        }
        guard let entry = dlsym(handle, "callrecRunLibrary") else { return loadFailure() }
        typealias Entry = @convention(c) (UnsafePointer<CChar>) -> Int32
        let run = unsafeBitCast(entry, to: Entry.self)
        return json.withCString { run($0) }
    }

    /// Разбор записи в LibraryRuntime (`callrecRunAnalysis`): `[каталог, сервис]`.
    static func runAnalysis(_ arguments: [String]) -> Int32 {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let adjacent = executable.deletingLastPathComponent()
        let candidates = [adjacent.deletingLastPathComponent().appendingPathComponent("Frameworks/libLibraryRuntime.dylib"),
                          adjacent.appendingPathComponent("libLibraryRuntime.dylib")]
        guard let library = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let handle = dlopen(library.path, RTLD_NOW | RTLD_LOCAL),
              let entry = dlsym(handle, "callrecRunAnalysis"),
              let data = try? JSONEncoder().encode(arguments) else { return loadFailure() }
        typealias Entry = @convention(c) (UnsafePointer<CChar>) -> Int32
        let run = unsafeBitCast(entry, to: Entry.self)
        return String(decoding: data, as: UTF8.self).withCString { run($0) }
    }

    private static func loadFailure() -> Int32 {
        FileHandle.standardError.write(Data("Не удалось загрузить LibraryRuntime\n".utf8))
        return 1
    }
}

@MainActor
enum SettingsWindowProcess {
    private static var host: SettingsBridgeHost?
    private static var callback: SettingsEventCallback?
    private static var token: String { ProcessInfo.processInfo.environment[ControlMessage.tokenEnv] ?? "" }

    static func run(arguments: [String], models: SettingsCatalogCall, entry: (SettingsCall) -> Int32) -> Int32 {
        let snapshot = arguments.contains("--snapshot")
        let safe = snapshot || DiagnosticIsolation.isActive
        if snapshot, !AppSettings.homeOverridden {
            FileHandle.standardError.write(Data("Для снимков настроек задайте CALLRECORDER_HOME.\n".utf8))
            return 2
        }
        if arguments.contains("--check-controls"), !snapshot { return 2 }

        let root = snapshot ? AppSettings.dataRoot.appendingPathComponent("settings-data") : AppSettings.dataRoot
        let preferences: AppPreferences
        var services: SettingsServices
        if safe {
            preferences = snapshot ? SettingsFixture.preferences(root: root) : DiagnosticPreferences()
            services = snapshot ? SettingsFixture.services(root: root, probe: arguments.contains("--check-controls")) : SettingsServices()
        } else {
            preferences = AppSettings.defaults
            services = SettingsServices.live(root: root)
            services.changed = {
                DistributedNotificationCenter.default().postNotificationName(
                    .settingsWindowChanged, object: nil, userInfo: nil, deliverImmediately: true)
            }
            services.send = send
            services.openModels = openModels
        }

        services.models = { id in
            let request = SettingsModelRequest(root: root, select: id)
            let data = try JSONEncoder().encode(request)
            guard let response = String(decoding: data, as: UTF8.self).withCString({ models($0) }) else {
                throw CatalogFailure(message: "Не удалось открыть список моделей.")
            }
            defer { free(response) }
            let catalog = try JSONDecoder().decode(SettingsModelCatalog.self, from: Data(String(cString: response).utf8))
            if let error = catalog.error { throw CatalogFailure(message: error) }
            return catalog
        }

        let app = NSApplication.shared
        app.mainMenu = MainMenu.make()
        let session = SettingsBridgeHost(preferences: preferences, services: services, root: root,
                                         folderLocked: !snapshot && AppSettings.homeOverridden)
        if snapshot {
            session.updateStatus(SettingsFixture.update)
            if arguments.contains("--check-controls") {
                session.onTestCommand = { [weak session] command in
                    switch command {
                    case .migrateRecordings: session?.migrationReply(phase: "done", text: "Перенесено записей: 1.")
                    case .checkForUpdates: session?.updateStatus(SettingsFixture.update)
                    default: break
                    }
                }
            }
        }
        host = session
        session.onEvent = { event in
            guard let callback, let data = try? JSONEncoder().encode(event) else { return }
            String(decoding: data, as: UTF8.self).withCString { callback($0) }
        }
        var observers: [NSObjectProtocol] = []
        let center = DistributedNotificationCenter.default()
        let receiver = URLEventReceiver { URLForward.post($0, token: token) }
        if !safe {
            receiver.install()
            for name in [Notification.Name.migrationReply, .updateStatus, .apiState, .showUpdatesTab, WindowProcess.showS3Notification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak session] note in
                    MainActor.assumeIsolated {
                        switch name {
                        case .migrationReply:
                            session?.migrationReply(phase: note.userInfo?["state"] as? String,
                                                    text: note.userInfo?["text"] as? String)
                        case .updateStatus:
                            if let status = UpdateStatus(dictionary: note.userInfo) { session?.updateStatus(status) }
                        case .apiState:
                            session?.apiState(note.userInfo?["error"] as? String ?? "")
                        case .showUpdatesTab: session?.showUpdates()
                        case WindowProcess.showS3Notification:
                            if note.userInfo?["token"] as? String == token { session?.showS3() }
                        default: break
                        }
                    }
                })
            }
        }
        let parentWatch = ParentWatch.parentPID().map { pid in
            ParentWatch.watch(pid: pid) {
                MainActor.assumeIsolated { session.flush(); NSApp.terminate(nil) }
            }
        }
        defer {
            parentWatch?.cancel()
            observers.forEach(center.removeObserver)
            session.flush()
            callback = nil
            host = nil
        }
        return withExtendedLifetime(receiver) { entry(call) }
    }

    private struct CatalogFailure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    private static let call: SettingsCall = { json, events in
        let response: String? = MainActor.assumeIsolated {
            guard let host, let command = try? JSONDecoder().decode(SettingsCommand.self, from: Data(String(cString: json).utf8))
            else { return nil }
            if let events { callback = events }
            let reply = host.handle(command)
            guard let data = try? JSONEncoder().encode(reply) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        return response?.withCString { strdup($0) }
    }

    static func send(_ command: ControlCommand) {
        guard !token.isEmpty else { return }
        DistributedNotificationCenter.default().postNotificationName(
            .controlCommand, object: nil, userInfo: ControlMessage(command: command).userInfo(token: token),
            deliverImmediately: true)
    }

    private static func openModels() {
        if token.isEmpty {
            openStandalone(arguments: [WindowProcess.libraryArg, WindowProcess.modelsArg])
        } else {
            requestWindow("models")
        }
    }

    static func requestWindow(_ destination: String) {
        guard !token.isEmpty else { return }
        DistributedNotificationCenter.default().postNotificationName(
            WindowProcess.openWindowNotification, object: nil,
            userInfo: ["token": token, "destination": destination], deliverImmediately: true)
    }

    static func openStandalone(arguments: [String]) {
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        if let parent = ParentWatch.parentPID() { environment[ParentWatch.pidEnv] = String(parent) }
        child.environment = environment
        try? child.run()
    }
}

@MainActor
private enum SettingsFixture {
    static func preferences(root: URL) -> DiagnosticPreferences {
        let archive = root.deletingLastPathComponent().appendingPathComponent("Архив встреч")
        let recordings = root.appendingPathComponent("recordings", isDirectory: true)
        for folder in [archive, recordings] {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try? FileManager.default.createDirectory(at: recordings.appendingPathComponent("20261217-100000-demo"),
                                                 withIntermediateDirectories: true)
        return DiagnosticPreferences(values: [
            Keys.autoRecord: true, Keys.autoRecordAppChoices: ["com.example.meet"],
            Keys.speakerOwnNames: "Мира Волкова, Mira Volkova", Keys.exclusions: ["com.example.support"],
            Keys.recordingsFolder: archive.path, Keys.recordingsFolderPrevious: recordings.path,
            Keys.s3Upload: true, Keys.s3Endpoint: "https://s3.example.test", Keys.s3Region: "ru-central1",
            Keys.s3Bucket: "meeting-archive",
            // Снимки разных сервисов разбора: CALLRECORDER_SNAPSHOT_ANALYSIS=ollama|anthropic-api|openai-api.
            Keys.analysisService: ProcessInfo.processInfo.environment["CALLRECORDER_SNAPSHOT_ANALYSIS"] ?? "claude-code",
        ])
    }

    static func services(root: URL, probe: Bool) -> SettingsServices {
        var result = SettingsServices()
        var credentials = S3Credentials(accessKeyId: "DEMO-ACCESS-KEY", secretAccessKey: "fixture")
        result.loadCredentials = { credentials }
        result.saveCredentials = { credentials = $0 }
        result.token = { "fixture-token" }
        var analysisKeys = ["anthropic-api": "fixture"]
        result.hasAnalysisKey = { analysisKeys[$0] != nil }
        result.saveAnalysisKey = { account, key in analysisKeys[account] = key.isEmpty ? nil : key }
        result.backupKey = { "crvb1-fixture" }
        result.restoreVoices = { "Восстановлено людей: 2." }
        result.chooseFolder = { _ in
            let folder = root.deletingLastPathComponent().appendingPathComponent("Новая папка записей")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }
        result.chooseApp = {
            let app = root.appendingPathComponent("Calls.app")
            let contents = app.appendingPathComponent("Contents")
            try? FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": "com.example.calls", "CFBundlePackageType": "APPL"],
                format: .xml, options: 0) {
                try? data.write(to: contents.appendingPathComponent("Info.plist"))
            }
            return app
        }
        result.confirmMigration = { _, _, _ in true }
        var granted: Set<SettingsPermission> = probe ? [] : [.microphone, .systemAudio]
        result.permission = { granted.contains($0) ? .granted : .notDetermined }
        result.requestPermission = { granted.insert($0) }
        var login = false
        result.loginEnabled = { login }
        result.setLogin = { login = $0 }
        result.appName = { id in
            switch id {
            case "ru.yandex.desktop.telemost": return "Яндекс Телемост"
            case "us.zoom.xos": return "Zoom"
            case "com.example.meet": return "Командные встречи"
            default: return id
            }
        }
        return result
    }

    static var update: UpdateStatus {
        var status = UpdateStatus(phase: .available, version: "1.5.0", build: 150)
        status.newVersion = "1.6.0"
        status.notes = "Поиск по настройкам и обновлённый вид библиотеки встреч."
        status.lastCheck = Date(timeIntervalSince1970: 1_797_521_400)
        status.losesPermissions = true
        return status
    }
}
