import SettingsBridge
import XCTest
import CaptureKit
@testable import CallRecorder

final class FakeScreen: ScreenRecordingPort {
    let file: URL
    var dir: URL { file.deletingLastPathComponent() }
    var onFailure: ((String) -> Void)?
    var started = 0, stopped = 0
    init(file: URL) { self.file = file }
    /// Как настоящий AVAssetWriter: файл появляется при старте.
    func start() { started += 1; FileManager.default.createFile(atPath: file.path, contents: Data()) }
    func stopAndWait(timeout: TimeInterval) { stopped += 1 }
}

@MainActor
final class ScreenRecordingTests: XCTestCase {
    func testOffByDefaultRecordsOnlySound() throws {
        let h = try Harness()
        XCTAssertFalse(h.settings.recordScreen)
        h.screenAllowed = true
        h.boot()
        h.controller.startManually()
        XCTAssertEqual(h.controller.phase, .recording)
        XCTAssertTrue(h.screens.isEmpty)
        XCTAssertEqual(h.screenAccessRequests, 0)
    }

    func testEnabledStartsWithSoundAndStopsWhenSaved() throws {
        let h = try Harness()
        h.settings.recordScreen = true
        h.screenAllowed = true
        h.boot()
        h.controller.startManually()
        XCTAssertEqual(h.screens.count, 1)
        XCTAssertEqual(h.screens[0].started, 1)
        XCTAssertEqual(h.screens[0].dir, h.captures[0].dir)
        XCTAssertNil(h.controller.displayError)
        h.controller.stopManually()
        XCTAssertEqual(h.screens[0].stopped, 0, "остановка в фоне, не на главном потоке")
        h.exec.drain()
        XCTAssertEqual(h.screens[0].stopped, 1)
        XCTAssertEqual(h.controller.phase, .idle)
    }

    func testWithoutPermissionSoundRecordsAndUserIsTold() throws {
        let h = try Harness()
        h.settings.recordScreen = true
        h.screenAllowed = false
        h.boot()
        h.controller.startManually()
        XCTAssertEqual(h.controller.phase, .recording)
        XCTAssertTrue(h.screens.isEmpty)
        XCTAssertEqual(h.screenAccessRequests, 1)
        XCTAssertEqual(h.controller.displayError, RecorderController.screenPermissionText)
    }

    func testScreenFailureKeepsSoundRecording() throws {
        let h = try Harness()
        h.settings.recordScreen = true
        h.screenAllowed = true
        h.boot()
        h.controller.startManually()
        h.screens[0].onFailure?("Запись экрана прервалась: тест.")
        h.exec.runMain()
        XCTAssertEqual(h.controller.phase, .recording)
        XCTAssertEqual(h.controller.displayError, "Запись экрана прервалась: тест. Звук записывается.")
    }

    func testSplitStartsScreenForNextPart() throws {
        let h = try Harness()
        h.settings.recordScreen = true
        h.screenAllowed = true
        h.boot()
        h.controller.startManually()
        XCTAssertTrue(h.controller.rotateRecording(reason: .manual))
        XCTAssertEqual(h.screens.count, 2)
        h.exec.drain()
        XCTAssertEqual(h.screens[0].stopped, 1)
        XCTAssertEqual(h.screens[1].stopped, 0)
    }

    func testFrameSizeKeepsAspectEvenAndCapped() {
        XCTAssertTrue(ScreenRecordingPlan.size(display: 3024, 1964) == (1920, 1246))
        XCTAssertTrue(ScreenRecordingPlan.size(display: 1440, 900) == (1440, 900))
        XCTAssertTrue(ScreenRecordingPlan.size(display: 1365, 767) == (1364, 766))
        XCTAssertTrue(ScreenRecordingPlan.size(display: 0, 0) == (2, 2))
        XCTAssertEqual(ScreenRecordingPlan.filename, "screen.mov")
    }

    func testSettingIsAToggleOffByDefault() {
        XCTAssertTrue(SettingsToggle.allCases.contains(.recordScreen))
        let prefs = UserDefaults(suiteName: "cr-screen-\(UUID().uuidString)")!
        AppSettings.registerDefaults(preferences: prefs)
        XCTAssertFalse(prefs.bool(forKey: Keys.recordScreen))
    }

    // MARK: Переключатель на плашке

    func testBadgeToggleStartsScreenInCurrentRecordingAndSavesSetting() throws {
        let h = try Harness()
        h.screenAllowed = true
        h.boot()
        h.controller.startManually()
        XCTAssertTrue(h.screens.isEmpty)
        XCTAssertFalse(h.controller.recordsScreen)
        h.controller.setRecordScreen(true)
        XCTAssertEqual(h.savedRecordScreen, [true])
        XCTAssertTrue(h.controller.recordsScreen)
        XCTAssertEqual(h.screens.count, 1)
        XCTAssertEqual(h.screens[0].started, 1)
        XCTAssertEqual(h.screens[0].file, h.captures[0].dir.appendingPathComponent("screen.mov"))
        XCTAssertEqual(h.controller.phase, .recording)
        h.controller.stopManually()
        h.exec.drain()
        XCTAssertEqual(h.screens[0].stopped, 1)
    }

    func testBadgeToggleOffStopsScreenButKeepsSound() throws {
        let h = try Harness()
        h.settings.recordScreen = true
        h.screenAllowed = true
        h.boot()
        h.controller.startManually()
        h.controller.setRecordScreen(false)
        XCTAssertEqual(h.savedRecordScreen, [false])
        XCTAssertFalse(h.controller.recordsScreen)
        XCTAssertEqual(h.screens[0].stopped, 0, "остановка в фоне")
        h.exec.drain()
        XCTAssertEqual(h.screens[0].stopped, 1)
        XCTAssertEqual(h.controller.phase, .recording)
        XCTAssertEqual(h.captures.count, 1)
        XCTAssertNil(h.controller.session?.screen)
        h.controller.stopManually()
        h.exec.drain()
        XCTAssertEqual(h.screens[0].stopped, 1, "выключенный экран второй раз не останавливается")
    }

    func testBadgeToggleOnAgainWritesNextFile() throws {
        let h = try Harness()
        h.settings.recordScreen = true
        h.screenAllowed = true
        h.boot()
        h.controller.startManually()
        h.controller.setRecordScreen(false)
        h.controller.setRecordScreen(true)
        XCTAssertEqual(h.screens.count, 2)
        XCTAssertEqual(h.screens[1].file.lastPathComponent, "screen-2.mov")
    }

    func testBadgeToggleWithoutPermissionAsksAndSoundContinues() throws {
        let h = try Harness()
        h.screenAllowed = false
        h.boot()
        h.controller.startManually()
        h.controller.setRecordScreen(true)
        XCTAssertTrue(h.screens.isEmpty)
        XCTAssertEqual(h.screenAccessRequests, 1)
        XCTAssertEqual(h.controller.displayError, RecorderController.screenPermissionText)
        h.controller.setRecordScreen(false)
        XCTAssertNil(h.controller.displayError, "выключили — предупреждение уходит")
        XCTAssertEqual(h.controller.phase, .recording)
    }

    func testBadgeToggleWhenIdleOnlySavesSetting() throws {
        let h = try Harness()
        h.screenAllowed = true
        h.boot()
        h.controller.setRecordScreen(true)
        XCTAssertEqual(h.savedRecordScreen, [true])
        XCTAssertTrue(h.screens.isEmpty)
        h.controller.startManually()
        XCTAssertEqual(h.screens.count, 1, "следующая запись уже с экраном")
    }

    func testScreenFileNames() {
        let dir = URL(fileURLWithPath: "/r/1")
        XCTAssertEqual(ScreenRecordingPlan.file(in: dir) { _ in false }.lastPathComponent, "screen.mov")
        let taken: Set<String> = ["screen.mov", "screen-2.mov"]
        XCTAssertEqual(ScreenRecordingPlan.file(in: dir) { taken.contains($0.lastPathComponent) }.lastPathComponent, "screen-3.mov")
    }
}
