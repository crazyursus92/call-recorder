import AppKit
import SettingsBridge
import UploadKit
import XCTest
@testable import CallRecorder

@MainActor
final class SettingsBridgeHostTests: XCTestCase {
    private struct Failure: LocalizedError {
        var errorDescription: String? { "Тестовый сбой" }
    }

    private func root() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    func testOnboardingActionsRemainAvailableInAppKit() throws {
        var opened = false
        var completed = false
        let onboarding = OnboardingContent(openSettings: { opened = true }, done: { completed = true },
                                           permissionState: { _ in .granted })
        func buttons(_ view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
        }
        let visible = buttons(onboarding.makeView())
        let settings = try XCTUnwrap(visible.first { $0.title == "Настройки S3…" })
        let done = try XCTUnwrap(visible.first { $0.title == "Готово" })
        settings.performClick(nil)
        done.performClick(nil)
        XCTAssertTrue(opened)
        XCTAssertTrue(completed)
    }

    func testToggleSliderTextAndModelChangesSurviveReopeningAndFlushOnClose() throws {
        let root = try root()
        let preferences = DiagnosticPreferences()
        var services = SettingsServices()
        var changes = 0
        var launch = false
        var modelsOpened = 0
        services.changed = { changes += 1 }
        services.setLogin = { launch = $0 }
        services.loginEnabled = { launch }
        services.openModels = { modelsOpened += 1 }
        var selected = "large-v3-turbo"
        services.models = { new in
            if let new { selected = new }
            var catalog = SettingsModelCatalog()
            catalog.selected = selected
            catalog.choices = ["large-v3-turbo", "large-v3"].map { SettingsModelChoice(id: $0, title: $0) }
            return catalog
        }
        let host = SettingsBridgeHost(preferences: preferences, services: services, root: root, folderLocked: true)
        let initial = host.handle(.connect).state
        for option in SettingsToggle.allCases {
            let value = initial.toggles[option] != true
            XCTAssertEqual(host.handle(.toggle(option, value)).state.toggles[option], value)
        }
        _ = host.handle(.startDelay(5))
        _ = host.handle(.stopDelay(60))
        _ = host.handle(.retentionDays(13))
        _ = host.handle(.exclusions(" com.example.test \n\n  Zoom\n"))
        _ = host.handle(.selectModel("large-v3"))
        _ = host.handle(.openModels)
        XCTAssertEqual(modelsOpened, 1)
        XCTAssertEqual(changes, 1)
        _ = host.handle(.ownNames("Мира Волкова"))
        _ = host.handle(.flush)
        XCTAssertEqual(changes, 2)

        let reopened = SettingsBridgeHost(preferences: preferences, services: services, root: root, folderLocked: true)
            .handle(.connect).state
        for option in SettingsToggle.allCases {
            XCTAssertEqual(reopened.toggles[option], initial.toggles[option] != true)
        }
        XCTAssertEqual(reopened.startDelay, 5)
        XCTAssertEqual(reopened.stopDelay, 60)
        XCTAssertEqual(reopened.retentionDays, 13)
        XCTAssertEqual(reopened.exclusions, "com.example.test\nZoom")
        XCTAssertEqual(reopened.ownNames, "Мира Волкова")
        XCTAssertEqual(reopened.selectedModel, "large-v3")
    }

    func testS3ValidationPersistenceAndAsyncConnectionReply() async throws {
        let root = try root()
        let preferences = DiagnosticPreferences()
        var services = SettingsServices()
        var credentials = S3Credentials(accessKeyId: "old", secretAccessKey: "secret-old")
        var failSave = true
        services.loadCredentials = { credentials }
        services.saveCredentials = {
            if failSave { throw Failure() }
            credentials = $0
        }
        services.testS3 = { config, credentials in
            XCTAssertEqual(config.prefix, "calls")
            XCTAssertEqual(credentials?.secretAccessKey, "secret-old")
        }
        let host = SettingsBridgeHost(preferences: preferences, services: services, root: root, folderLocked: true)
        var fields = SettingsS3Fields()
        fields.accessKey = "new"
        fields.bucket = "test-bucket"
        XCTAssertFalse(host.handle(.saveS3(fields, secret: "", test: false)).savedS3)
        fields.endpoint = "https://s3.example.test"
        fields.prefix = "calls/"
        fields.pathStyle = false
        XCTAssertFalse(host.handle(.saveS3(fields, secret: "other", test: false)).savedS3)
        XCTAssertEqual(preferences.string(forKey: Keys.s3Endpoint), "")
        XCTAssertEqual(credentials.accessKeyId, "old")
        failSave = false
        let completed = expectation(description: "async S3 reply")
        host.onEvent = { event in
            guard case .state(let state) = event else { return }
            XCTAssertEqual(state.s3Notice?.text, "Подключение работает")
            XCTAssertFalse(state.testingS3)
            completed.fulfill()
        }
        let result = host.handle(.saveS3(fields, secret: "", test: true))
        XCTAssertTrue(result.savedS3)
        XCTAssertTrue(result.state.testingS3)
        XCTAssertTrue(result.state.hasS3Secret)
        XCTAssertEqual(result.state.s3.accessKey, "new")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("secret-old"))
        await fulfillment(of: [completed], timeout: 2)
        host.flush()
        let reopened = SettingsBridgeHost(preferences: preferences, services: services, root: root, folderLocked: true)
            .handle(.connect).state
        XCTAssertEqual(reopened.s3.endpoint, fields.endpoint)
        XCTAssertEqual(reopened.s3.bucket, fields.bucket)
        XCTAssertEqual(reopened.s3.region, "us-east-1")
        XCTAssertEqual(reopened.s3.prefix, "calls")
        XCTAssertFalse(reopened.s3.pathStyle)
    }

    func testEnablingUploadAsksAboutExistingRecordings() throws {
        let root = try root()
        let directory = root.appendingPathComponent("recordings/20261217-100000-demo")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for track in ["mic", "system"] {
            try Data().write(to: directory.appendingPathComponent("\(track).m4a"))
        }
        let info = #"{"status":"finalized","started_at":"2026-12-17T10:00:00Z","ended_at":"2026-12-17T10:20:00Z"}"#
        try Data(info.utf8).write(to: directory.appendingPathComponent("capture.json"))
        var answer = SettingsServices.UploadChoice.cancel
        var services = SettingsServices()
        services.confirmUpload = { count in
            XCTAssertEqual(count, 1)
            return answer
        }
        let preferences = DiagnosticPreferences()
        let host = SettingsBridgeHost(preferences: preferences, services: services, root: root, folderLocked: true)
        XCTAssertEqual(host.handle(.toggle(.upload, true)).state.toggles[.upload], false)
        XCTAssertNil(preferences.object(forKey: Keys.s3UploadSince))
        answer = .new
        XCTAssertEqual(host.handle(.toggle(.upload, true)).state.toggles[.upload], true)
        XCTAssertNotNil(AppSettings.s3UploadSince(preferences: preferences))
        _ = host.handle(.toggle(.upload, false))
        answer = .all
        XCTAssertEqual(host.handle(.toggle(.upload, true)).state.toggles[.upload], true)
        XCTAssertNil(AppSettings.s3UploadSince(preferences: preferences))
        host.flush()
    }

    func testFolderSelectionAndMigrationConfirmation() throws {
        let base = try root()
        let root = base.appendingPathComponent("data")
        let other = base.appendingPathComponent("different")
        let original = root.appendingPathComponent("recordings")
        let recording = original.appendingPathComponent("20261217-100000-demo")
        try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        var accepted = false
        var sent: [ControlCommand] = []
        var services = SettingsServices()
        services.chooseFolder = { current in
            XCTAssertEqual(current.path, original.path)
            return other
        }
        services.confirmMigration = { count, previous, current in
            XCTAssertEqual(count, 1)
            XCTAssertEqual(previous.path, original.path)
            XCTAssertEqual(current.path, other.path)
            return accepted
        }
        services.send = { sent.append($0) }
        let prefs = DiagnosticPreferences()
        let host = SettingsBridgeHost(preferences: prefs, services: services, root: root, folderLocked: false)
        let selected = host.handle(.chooseFolder).state
        XCTAssertEqual(selected.folder, other.path)
        XCTAssertEqual(selected.migrationCount, 1)
        XCTAssertFalse(host.handle(.migrate).state.migrating)
        XCTAssertEqual(sent, [])
        accepted = true
        XCTAssertTrue(host.handle(.migrate).state.migrating)
        XCTAssertEqual(sent, [.migrateRecordings])
        host.migrationReply(phase: "done", text: "Перенесено записей: 1.")
        XCTAssertFalse(host.handle(.refreshPermissions).state.migrating)
        XCTAssertEqual(host.handle(.defaultFolder).state.folder, original.path)
    }

    func testPermissionRefreshAndEventsUseInjectedServices() async throws {
        let root = try root()
        var services = SettingsServices()
        var states: [SettingsPermission: SettingsAccess] = [:]
        var opened: [SettingsPermission] = []
        services.permission = { states[$0] ?? .notDetermined }
        services.requestPermission = { states[$0] = .granted }
        services.openPermission = { opened.append($0) }
        let host = SettingsBridgeHost(preferences: DiagnosticPreferences(), services: services,
                                      root: root, folderLocked: true)
        for permission in SettingsPermission.allCases { _ = host.handle(.openPermission(permission)) }
        XCTAssertEqual(opened, SettingsPermission.allCases)
        let changed = expectation(description: "permissions pushed to the window")
        changed.expectedFulfillmentCount = SettingsPermission.allCases.count
        let updates = expectation(description: "updates pane event")
        host.onEvent = { event in
            switch event {
            case .state: changed.fulfill()
            case .showUpdates: updates.fulfill()
            case .showS3: XCTFail("Unexpected S3 event")
            }
        }
        for permission in SettingsPermission.allCases { _ = host.handle(.requestPermission(permission)) }
        host.showUpdates()
        await fulfillment(of: [changed, updates], timeout: 2)
        let result = host.handle(.refreshPermissions).state
        XCTAssertTrue(result.screenRestartHint)
        XCTAssertTrue(SettingsPermission.allCases.allSatisfy { result.permissions[$0] == .granted })
    }
}
