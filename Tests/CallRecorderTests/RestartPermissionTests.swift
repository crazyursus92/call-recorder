import AppKit
import XCTest
@testable import CallRecorder

@MainActor
final class RestartPermissionTests: XCTestCase {
    func testPermissionButtonOffersRestartOnlyAfterRequestAndWhileIdle() {
        var requests = 0, restarts = 0
        let view = SpeakerAccessView(permissionGranted: { false }, requestPermission: { requests += 1 }, restart: { restarts += 1 })
        view.update(canRestart: true, granted: false)
        XCTAssertFalse(view.showsRestartHint); XCTAssertTrue(view.restartButton.isHidden)
        view.requestAccess()
        XCTAssertEqual(requests, 1); XCTAssertTrue(view.showsRestartHint); XCTAssertFalse(view.restartButton.isHidden)
        view.update(canRestart: false, granted: false)
        XCTAssertTrue(view.restartButton.isHidden); XCTAssertFalse(view.restartButton.isEnabled)
        view.performRestart(); XCTAssertEqual(restarts, 0)
        view.update(canRestart: true, granted: false)
        view.performRestart(); XCTAssertEqual(restarts, 1)
    }
    func testStatusCarriesMainProcessPermissionAndRestartPhase() throws {
        for phase in [ControlStatus.Phase.idle, .recording, .saving, .recovering] {
            let status = ControlStatus(phase: phase, autoRecord: true, screenCaptureGranted: false)
            let restored = try XCTUnwrap(ControlStatus(dictionary: status.dictionary()))
            XCTAssertEqual(restored.screenCaptureGranted, false)
            XCTAssertEqual(restored.canRestart, phase == .idle)
        }
    }
    func testOlderMainProcessDoesNotOfferUnsupportedRestart() throws {
        let legacy = try XCTUnwrap(ControlStatus(dictionary: ["phase": "idle", "auto": true]))
        XCTAssertFalse(legacy.canRestart)
        XCTAssertNil(legacy.screenCaptureGranted)
    }
    func testRestartRejectsRecordingSavingAndRecoveryWithoutLaunching() throws {
        let h = try Harness()
        var launched = 0, terminated = 0
        func restart() -> Bool { h.controller.restartIfIdle(launch: { launched += 1 }, terminate: { terminated += 1 }) }
        XCTAssertFalse(restart()) // восстановление
        h.boot(); h.controller.startManually()
        XCTAssertFalse(restart()); XCTAssertTrue(h.controller.isRecording)
        h.controller.stopManually(); XCTAssertFalse(restart()) // сохранение
        h.exec.drain()
        XCTAssertEqual(launched, 0); XCTAssertEqual(terminated, 0)
        XCTAssertTrue(restart()); XCTAssertEqual(launched, 1); XCTAssertEqual(terminated, 1)
        XCTAssertEqual(h.controller.phase, .recovering)
        h.controller.startManually(); XCTAssertFalse(h.controller.isRecording)
    }
    func testFailedRelaunchRestoresIdleAndAllowsRecording() throws {
        let h = try Harness(); h.boot()
        let restarted = h.controller.restartIfIdle(launch: { throw FakeCapture.Boom() }, terminate: { XCTFail("нельзя завершать при ошибке launcher") })
        XCTAssertFalse(restarted); XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertTrue(h.controller.lastError?.contains("перезапустить") == true)
        h.controller.startManually(); XCTAssertTrue(h.controller.isRecording)
        h.controller.stopManually(); h.exec.drain()
    }
    func testRestartArgumentsRejectMalformedOrNonParentIDs() {
        XCTAssertEqual(AppRelaunch.parentPID([AppRelaunch.argument, "123"]), 123)
        for args in [[], [AppRelaunch.argument], [AppRelaunch.argument, "0"], [AppRelaunch.argument, "1"],
                     [AppRelaunch.argument, "-4"], [AppRelaunch.argument, "nan"], [AppRelaunch.argument, "2", "extra"]] {
            XCTAssertNil(AppRelaunch.parentPID(args))
        }
    }
}
