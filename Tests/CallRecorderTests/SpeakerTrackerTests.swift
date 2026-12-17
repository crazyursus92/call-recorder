import XCTest
import SpeakerDebugStorage
import SpeakerCore
import DetectKit
@testable import CallRecorder

@MainActor
final class SpeakerTrackerTests: XCTestCase {
    func testOnlyAllowedAutomaticCallsLaunchAndStopBeforeFinalize() throws {
        let h = try Harness(); h.screenAllowed = true; h.settings.autoRecord = true; h.boot()
        h.detector.onStart?(h.client)
        XCTAssertEqual(h.speakerLaunches.count, 1)
        XCTAssertEqual(h.speakerLaunches[0].pid, h.client.pid)
        XCTAssertEqual(h.speakerLaunches[0].app, "zoom")
        h.controller.stopManually()
        XCTAssertEqual(h.trackers[0].stops, 1); XCTAssertEqual(h.trackers[0].waits, 0)
        h.exec.drain(); XCTAssertGreaterThan(h.trackers[0].waits, 0)
    }
    func testDisabledPermissionDeniedManualAndOtherAppDoNotLaunch() throws {
        for mode in 0..<4 {
            let h = try Harness(); h.screenAllowed = mode != 0; h.settings.autoRecord = true
            h.settings.speakerDetection = mode != 1; h.boot()
            if mode == 2 { h.controller.startManually() }
            else if mode == 3 {
                h.detector.onStart?(MicClient(pid: 111, processBundleID: "com.other", appBundleID: "com.other", appName: "Other"))
            } else { h.detector.onStart?(h.client) }
            XCTAssertTrue(h.trackers.isEmpty); h.controller.stopManually(); h.exec.drain()
        }
    }
    func testSleepFailureAndSettingOffStopTracker() throws {
        for mode in 0..<3 {
            let h = try Harness(); h.screenAllowed = true; h.settings.autoRecord = true; h.boot()
            h.detector.onStart?(h.client)
            if mode == 0 { h.controller.willSleep() }
            else if mode == 1 { h.captures[0].onError?(FakeCapture.Boom()) }
            else { h.settings.speakerDetection = false; h.controller.settingsChanged() }
            XCTAssertEqual(h.trackers[0].stops, 1)
            h.controller.stopManually(); h.exec.drain()
        }
    }
    func testRecoveryCreatesSpeakersAndMetaBeforeEnqueue() throws {
        let h = try Harness()
        let dir = try h.makeRecording("20261208-100000-spkr", meta: true)
        var journal = try SpeakerJournal(directory: dir, app: "us.zoom.xos")
        try journal.append(.init(t: 3, name: "A", conf: 0.9, reason: "border")); try journal.close()
        h.boot()
        XCTAssertEqual(h.queue.enqueued, [dir.lastPathComponent])
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("meta.json"))) as? [String: Any])
        let speakers = try XCTUnwrap(meta["speakers"] as? [String: Any])
        XCTAssertEqual(speakers["file"] as? String, "speakers.json"); XCTAssertEqual(speakers["schema"] as? Int, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("speakers.json").path))
    }
    func testPreferenceDefaultsEnabledPreservesExplicitFalse() {
        let empty = DiagnosticPreferences(); AppSettings.registerDefaults(preferences: empty)
        XCTAssertTrue(empty.bool(forKey: Keys.speakerDetection))
        XCTAssertFalse(empty.bool(forKey: Keys.speakerDebugImages))
        XCTAssertEqual(empty.double(forKey: Keys.speakerDebugRetentionHours), 48)
        XCTAssertEqual(empty.string(forKey: Keys.speakerOwnNames), "")
        let disabled = DiagnosticPreferences(values: [Keys.speakerDetection: false]); AppSettings.registerDefaults(preferences: disabled)
        XCTAssertFalse(disabled.bool(forKey: Keys.speakerDetection))
    }

    func testDebugConfigurationIsOptInAndOutsideRecordings() throws {
        for enabled in [false, true] {
            let h = try Harness(); h.screenAllowed = true; h.settings.autoRecord = true
            h.settings.speakerDebugImages = enabled; h.settings.speakerOwnNames = "Валерий, Valery"
            h.boot(); h.detector.onStart?(h.client)
            let launch = try XCTUnwrap(h.speakerLaunches.first)
            XCTAssertEqual(launch.configuration.ownNames, "Валерий, Valery")
            XCTAssertEqual(launch.configuration.debugRoot, enabled ? SpeakerDebugFiles.root(dataRoot: h.root) : nil)
            XCTAssertFalse(launch.configuration.debugRoot?.path.hasPrefix(h.recordings.path) ?? false)
            h.controller.stopManually(); h.exec.drain()
        }
    }
    func testStartupCleansDebugEvenWhenCaptureOptionOffUsingRetentionSetting() throws {
        let h = try Harness(); h.settings.speakerDebugImages = false; h.settings.speakerDebugRetentionHours = 4
        let root = SpeakerDebugFiles.root(dataRoot: h.root)
        let old = try SpeakerDebugStore(root: root, recordingID: "old").directory
        let fresh = try SpeakerDebugStore(root: root, recordingID: "fresh").directory
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5 * 3600)], ofItemAtPath: old.path)
        h.boot()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.recordings.path))
    }

    func testTrackerReleasedAfterStopIncludingAudioFailure() throws {
        for failStop in [false, true] {
            let h = try Harness(); h.screenAllowed = true; h.settings.autoRecord = true; h.boot()
            h.detector.onStart?(h.client)
            weak let tracker = h.trackers.first
            h.trackers.removeAll()
            h.captures[0].failStop = failStop
            h.controller.stopManually(); h.exec.drain()
            XCTAssertNil(tracker)
            XCTAssertEqual(h.controller.phase, .idle)
        }
    }

    func testLaunchFailureKeepsAudioAndOldMetadata() throws {
        let h = try Harness(); h.screenAllowed = true; h.failSpeakerLaunch = true
        h.settings.autoRecord = true; h.boot(); h.detector.onStart?(h.client)
        XCTAssertTrue(h.controller.isRecording)
        let dir = try XCTUnwrap(h.controller.session?.directory)
        h.controller.stopManually(); h.exec.drain()
        XCTAssertEqual(h.queue.enqueued, [dir.lastPathComponent])
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("meta.json"))) as? [String: Any])
        XCTAssertNil(meta["speakers"])
    }
}

extension SpeakerTrackerTests {
    func testEveryAutomaticStartDecisionEmitsPublicReason() throws {
        let outcomes: [SpeakerStartEvent.Outcome] = [.started, .settingOff, .noScreenPermission, .unsupportedApp, .launchFailed]
        for (index, outcome) in outcomes.enumerated() {
            let h = try Harness(); h.settings.autoRecord = true; h.screenAllowed = index != 2
            h.settings.speakerDetection = index != 1; h.failSpeakerLaunch = index == 4; h.boot()
            let client = index == 3
                ? MicClient(pid: 111, processBundleID: "com.other", appBundleID: "com.other", appName: "Other") : h.client
            h.detector.onStart?(client)
            XCTAssertEqual(h.speakerEvents, [.init(outcome: outcome, app: client.appBundleID, pid: client.pid)])
            XCTAssertTrue(h.controller.isRecording, "пропуск трекера не отменяет аудио")
            h.controller.stopManually(); h.exec.drain()
        }
        let manual = try Harness(); manual.screenAllowed = true; manual.boot(); manual.controller.startManually()
        XCTAssertTrue(manual.speakerEvents.isEmpty)
        manual.controller.stopManually(); manual.exec.drain()
    }
    func testTelemostWithoutScreenPermissionReportsReason() throws {
        let h = try Harness(); h.settings.autoRecord = true; h.screenAllowed = false; h.boot()
        let client = MicClient(pid: 123, processBundleID: "ru.yandex.desktop.telemost", appBundleID: "ru.yandex.desktop.telemost", appName: "Телемост")
        h.detector.onStart?(client)
        XCTAssertEqual(h.speakerEvents, [.init(outcome: .noScreenPermission, app: client.appBundleID, pid: 123)])
        h.controller.stopManually(); h.exec.drain()
    }
}
