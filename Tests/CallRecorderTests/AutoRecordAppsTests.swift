import AppKit
import DetectKit
import XCTest
import SettingsBridge
@testable import CallRecorder

@MainActor
final class AutoRecordAppsTests: XCTestCase {
    func testManyCustomAppsRemainInSettingsSnapshot() {
        let ids = (1...30).map { "app.calls\($0)" }
        let preferences = DiagnosticPreferences(values: [Keys.autoRecordApps: ids])
        let host = SettingsBridgeHost(preferences: preferences, services: SettingsServices(),
                                      root: FileManager.default.temporaryDirectory, folderLocked: true)
        let state = host.handle(.connect).state
        XCTAssertEqual(state.apps.filter(\.isEnabled).map(\.id), ids)
        XCTAssertEqual(state.apps.filter(\.isBuiltIn).map(\.id), DetectorConfig.defaultAllowedApps)
    }

    func testMissingKeyMigratesToDefaultsButExplicitEmptyAndCustomSurvive() {
        let missing = DiagnosticPreferences(values: [Keys.autoRecord: true])
        XCTAssertEqual(AppSettings.detectorConfig(preferences: missing).allowedApps, DetectorConfig.defaultAllowedApps)
        AppSettings.registerDefaults(preferences: missing)
        XCTAssertEqual(missing.stringArray(forKey: Keys.autoRecordApps), DetectorConfig.defaultAllowedApps)
        XCTAssertTrue(missing.bool(forKey: Keys.autoRecord))
        for selected in [[], ["com.example.calls"]] {
            let existing = DiagnosticPreferences(values: [Keys.autoRecordApps: selected])
            AppSettings.registerDefaults(preferences: existing)
            XCTAssertEqual(AppSettings.detectorConfig(preferences: existing).allowedApps, selected)
        }
    }

    func testAddDisableReloadAndRemoveApplication() throws {
        let root = try XCTUnwrap(ProcessInfo.processInfo.environment["CALLRECORDER_HOME"])
        let folder = URL(fileURLWithPath: root).appendingPathComponent(UUID().uuidString)
        let application = folder.appendingPathComponent("Calls.app")
        try FileManager.default.createDirectory(at: application.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plist: [String: String] = ["CFBundleIdentifier": "COM.Example.Calls", "CFBundleName": "Calls", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: application.appendingPathComponent("Contents/Info.plist"))
        let preferences = DiagnosticPreferences()
        let selection = AutoRecordAppSelection(preferences: preferences)
        XCTAssertEqual(try selection.addApplication(at: application), "com.example.calls")
        _ = try selection.addApplication(at: application)
        XCTAssertEqual(selection.allowed.filter { $0 == "com.example.calls" }.count, 1)
        selection.setEnabled(false, id: "COM.Example.Calls")
        let reloaded = AutoRecordAppSelection(preferences: preferences)
        XCTAssertTrue(reloaded.choices.contains("com.example.calls"))
        XCTAssertFalse(reloaded.allowed.contains("com.example.calls"))
        reloaded.setEnabled(true, id: "com.example.calls")
        XCTAssertTrue(AppSettings.detectorConfig(preferences: preferences).allowedApps.contains("com.example.calls"))
        reloaded.remove(id: "COM.Example.Calls")
        XCTAssertFalse(reloaded.choices.contains("com.example.calls"))
        XCTAssertFalse(reloaded.allowed.contains("com.example.calls"))
        let before = reloaded.allowed
        XCTAssertThrowsError(try reloaded.addApplication(at: folder))
        XCTAssertEqual(reloaded.allowed, before)
    }

    func testBridgeAppCommandsPersistAndNotify() {
        let custom = "com.example.calls"
        let preferences = DiagnosticPreferences(values: [Keys.autoRecordApps: DetectorConfig.defaultAllowedApps + [custom]])
        var changes = 0
        var services = SettingsServices()
        services.changed = { changes += 1 }
        let host = SettingsBridgeHost(preferences: preferences, services: services,
                                      root: FileManager.default.temporaryDirectory, folderLocked: true)
        for id in DetectorConfig.defaultAllowedApps {
            let state = host.handle(.enableApp(id, false)).state
            XCTAssertFalse(state.apps.first { $0.id == id }?.isEnabled ?? true)
        }
        let state = host.handle(.removeApp(custom)).state
        XCTAssertEqual(state.apps.map(\.id), DetectorConfig.defaultAllowedApps)
        XCTAssertEqual(AppSettings.detectorConfig(preferences: preferences).allowedApps, [])
        host.flush()
        XCTAssertEqual(changes, 1)
    }

    func testManualRecordingPrefersAllowedOwnerThenFallsBackToOtherClient() throws {
        let dia = MicClient(pid: 30, processBundleID: "company.thebrowser.dia.helper", appBundleID: "company.thebrowser.dia", appName: "Dia")
        let zoom = MicClient(pid: 40, processBundleID: "us.zoom.aomhost", appBundleID: "US.ZOOM.XOS", appName: "Zoom")
        let h = try Harness()
        h.boot()
        h.micClients = [dia, zoom]
        h.controller.startManually()
        XCTAssertEqual(h.controller.session?.appName, "Zoom")
        XCTAssertEqual(h.controller.session?.manual, true)
        h.controller.stopManually(); h.exec.drain()
        h.micClients = [dia]
        h.controller.startManually()
        XCTAssertEqual(h.controller.session?.appName, "Dia")
        h.controller.stopManually(); h.exec.drain()
    }

    func testAllowedAppsChangesPropagateToRunningDetector() throws {
        let h = try Harness()
        h.settings.autoRecord = true
        h.boot()
        h.settings.detector.allowedApps = []
        h.controller.settingsChanged()
        XCTAssertEqual(h.detector.updates.last?.allowedApps, [])
        XCTAssertEqual(h.queue.configChanges, 0)
    }
}
