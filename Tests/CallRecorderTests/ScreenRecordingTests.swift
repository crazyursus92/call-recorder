import SettingsBridge
import XCTest
import CaptureKit
@testable import CallRecorder

final class FakeScreen: ScreenRecordingPort {
    let dir: URL
    var onFailure: ((String) -> Void)?
    var started = 0, stopped = 0
    init(dir: URL) { self.dir = dir }
    func start() { started += 1 }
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
}
