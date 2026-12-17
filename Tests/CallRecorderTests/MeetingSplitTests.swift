import AppKit
import Foundation
import XCTest
@testable import CallRecorder

final class MeetingTitleTests: XCTestCase {
    func testRealGenericTitlesAndSuffixes() {
        for title in ["Zoom Meeting", "Zoom Meeting  40-minutes", "Connecting...", "Menu window", "Zoom", "Zoom Workplace",
                      "Call", "Телемост", "Яндекс Телемост", "  zOoM meeting other  ", "Call — Яндекс Телемост", ""] {
            XCTAssertNil(MeetingTitle.normalize(title), title)
        }
        XCTAssertNil(MeetingTitle.normalize(nil))
        XCTAssertEqual(MeetingTitle.normalize("  Планирование \n  команды — Яндекс Телемост  "), "Планирование команды")
        XCTAssertEqual(MeetingTitle.normalize("Demo - zOoM"), "Demo")
        XCTAssertEqual(MeetingTitle.normalize("Design – Zoom Workplace"), "Design")
        XCTAssertEqual(MeetingTitle.normalize("Проект - этап 2"), "Проект - этап 2")
    }
    func testSharedServiceTitlesAndYandexSuffix() {
        for title in ["Yandex Telemost", "yandex TELEMOST", "Zoom Floating Video Window", "zoom floating video window",
                      "Here's a recap of your meeting", "Here\u{2019}s a recap of your meeting", "HERE’S A RECAP OF YOUR MEETING",
                      "Call — Yandex Telemost"] {
            XCTAssertNil(MeetingTitle.normalize(title), title)
        }
        for sep in ["—", "–", "-"] {
            XCTAssertEqual(MeetingTitle.normalize("Планирование \(sep) Yandex Telemost"), "Планирование")
        }
        for real in ["Обсуждение Yandex Telemost API", "Zoom floating video window: баг", "Recap of your meeting with Bob"] {
            XCTAssertEqual(MeetingTitle.normalize(real), real)
        }
    }
    func testDecisionTableAndCandidateDuration() {
        let t = Date(timeIntervalSince1970: 1000)
        var state = MeetingTitleState(title: "Zoom Meeting")
        XCTAssertEqual(state.observe("A", at: t, recordingAge: 100), .refine("A"))
        XCTAssertEqual(state.observe("call", at: t + 10, recordingAge: 110), .none)
        XCTAssertEqual(state.current, "A")
        XCTAssertEqual(state.observe("a", at: t + 20, recordingAge: 120), .none)
        XCTAssertEqual(state.observe("B", at: t + 30, recordingAge: 130), .none)
        XCTAssertEqual(state.observe("B", at: t + 40, recordingAge: 140), .none)
        XCTAssertEqual(state.observe("B", at: t + 50, recordingAge: 150), .rotate("B"))
    }
    func testReturnGenericAndThirdTitleBreakConsecutiveCandidate() {
        let t = Date()
        for interrupted in ["A", "Menu window", "C"] {
            var state = MeetingTitleState(title: "A")
            XCTAssertEqual(state.observe("B", at: t, recordingAge: 100), .none)
            XCTAssertEqual(state.observe(interrupted, at: t + 10, recordingAge: 110), .none)
            XCTAssertEqual(state.observe("B", at: t + 20, recordingAge: 120), .none)
            XCTAssertEqual(state.observe("B", at: t + 30, recordingAge: 130), .none)
            XCTAssertEqual(state.observe("B", at: t + 40, recordingAge: 140), .rotate("B"))
        }
    }
    func testFirstMinuteRefinesAndClockRollbackRestartsConfirmation() {
        let t = Date()
        var state = MeetingTitleState(title: "A")
        XCTAssertEqual(state.observe("B", at: t, recordingAge: 59), .refine("B"))
        XCTAssertEqual(state.observe("C", at: t + 1, recordingAge: 60), .none)
        XCTAssertEqual(state.observe("C", at: t - 10, recordingAge: 100), .none)
        XCTAssertEqual(state.observe("C", at: t, recordingAge: 110), .none)
        XCTAssertEqual(state.observe("C", at: t + 10, recordingAge: 120), .rotate("C"))
    }
}

@MainActor
final class MeetingSplitTests: XCTestCase {
    private func start(_ h: Harness, manual: Bool = false) {
        h.settings.autoRecord = !manual; h.boot()
        if manual { h.micClients = [h.client]; h.controller.startManually() }
        else { h.detector.isCallActive = true; h.detector.onStart?(h.client) }
    }
    private func detectorCounts(_ h: Harness) -> [Int] { [h.detector.starts, h.detector.stops, h.detector.resets, h.detector.suppresses] }
    private func info(_ directory: URL) throws -> SessionInfo {
        try JSONDecoder().decode(SessionInfo.self, from: Data(contentsOf: directory.appendingPathComponent("session.json")))
    }
    private func meta(_ directory: URL) throws -> RecordingMeta {
        try JSONDecoder().decode(RecordingMeta.self, from: Data(contentsOf: directory.appendingPathComponent("meta.json")))
    }
    private func poll(_ h: Harness, _ title: String?, after seconds: Double) {
        h.clock += seconds; h.title = title; h.controller.checkMeetingTitle()
    }
    func testManualAndAutomaticRotationKeepSourceModeAndDetectorAndLinkBothMetas() throws {
        for manual in [false, true] {
            let h = try Harness(); h.screenAllowed = true; start(h, manual: manual)
            let old = try XCTUnwrap(h.controller.session), counts = detectorCounts(h)
            h.controller.splitManually()
            let new = try XCTUnwrap(h.controller.session)
            XCTAssertNotEqual(new.id, old.id); XCTAssertEqual(new.manual, manual); XCTAssertEqual(new.source, old.source)
            XCTAssertEqual(h.controller.phase, .recording); XCTAssertEqual(detectorCounts(h), counts)
            XCTAssertEqual(h.controller.pendingSaves, [old.id]); XCTAssertEqual(h.captures[0].stopCalls, 0)
            XCTAssertEqual(h.captures[1].startCalls, 1)
            XCTAssertEqual(try info(old.directory).split?.nextID, new.id)
            XCTAssertEqual(try info(new.directory).split?.previousID, old.id)
            if !manual {
                XCTAssertTrue(h.detector.isCallActive)
                XCTAssertEqual(h.trackers[0].stops, 1); XCTAssertEqual(h.trackers[0].waits, 0)
                XCTAssertEqual(h.speakerLaunches.map(\.directory), [old.directory, new.directory])
            }
            h.exec.drain()
            XCTAssertEqual(h.controller.phase, .recording); XCTAssertEqual(detectorCounts(h), counts)
            XCTAssertEqual(try meta(old.directory).split, RecordingSplit(reason: .manual, nextID: new.id))
            h.controller.stopManually(); h.exec.drain()
            XCTAssertEqual(try meta(new.directory).split, RecordingSplit(reason: .manual, previousID: old.id))
        }
    }
    func testNewCaptureStartsBeforeOldStopEvenWithSlowFinalization() throws {
        let h = try Harness(); start(h)
        h.captures[0].beforeStop = { Thread.sleep(forTimeInterval: 0.1) }
        let start = ProcessInfo.processInfo.systemUptime
        h.controller.splitManually()
        let rotation = ProcessInfo.processInfo.systemUptime - start
        XCTAssertNil(h.captures[0].stoppedUptime)
        XCTAssertNotNil(h.captures[1].startedUptime)
        h.exec.drain()
        let difference = try XCTUnwrap(h.captures[1].startedUptime) - XCTUnwrap(h.captures[0].stoppedUptime)
        XCTAssertLessThanOrEqual(difference, 0, "старый захват не останавливаем до нового")
        print("fake rotation_wall_ms=\(rotation*1000) capture_gap_ms=\(max(0,difference)*1000) overlap_ms=\(-difference*1000) old_finalize_delay_ms=100")
        h.controller.stopManually(); h.exec.drain()
    }
    func testMultipleSavesMayFinishOutOfOrderAndTerminationWaitsForAll() throws {
        let h = try Harness(); start(h)
        let first = try XCTUnwrap(h.controller.session)
        h.controller.splitManually()
        let second = try XCTUnwrap(h.controller.session)
        h.controller.rotateRecording(reason: .titleChanged, title: "Third")
        let third = try XCTUnwrap(h.controller.session)
        var terminations = 0
        XCTAssertTrue(h.controller.prepareToTerminate { terminations += 1 })
        XCTAssertEqual(h.controller.pendingSaves.count, 3)
        h.exec.runOneBackground(at: 2); h.exec.runMain()
        XCTAssertEqual(h.controller.phase, .saving); XCTAssertEqual(terminations, 0)
        h.exec.runOneBackground(at: 1); h.exec.runMain()
        XCTAssertEqual(h.controller.phase, .saving); XCTAssertEqual(terminations, 0)
        h.exec.drain()
        XCTAssertEqual(terminations, 1); XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertEqual(h.queue.enqueued, [third.id, second.id, first.id])
        XCTAssertEqual(try meta(second.directory).split, RecordingSplit(reason: .titleChanged, previousID: first.id, nextID: third.id))
    }
    func testFailedStartLeavesOldAudioTrackerAndMetadataUntouched() throws {
        let h = try Harness(); h.screenAllowed = true; start(h)
        let old = try XCTUnwrap(h.controller.session), counts = detectorCounts(h)
        h.failNextStart = true; h.controller.splitManually()
        XCTAssertEqual(h.controller.session?.id, old.id); XCTAssertEqual(h.controller.phase, .recording)
        XCTAssertTrue(h.controller.pendingSaves.isEmpty); XCTAssertEqual(h.captures[0].stopCalls, 0)
        XCTAssertEqual(h.trackers[0].stops, 0); XCTAssertEqual(detectorCounts(h), counts)
        XCTAssertNil(try info(old.directory).split)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.recordings.path), [old.id])
        h.controller.stopManually(); h.exec.drain()
    }
    func testOldCaptureErrorsAndSaveFailureDoNotStopNewCapture() throws {
        let h = try Harness(); start(h)
        let oldError = h.captures[0].onError
        h.captures[0].failStop = true; h.controller.splitManually()
        let nextID = h.controller.session?.id, counts = detectorCounts(h)
        oldError?(FakeCapture.Boom()); h.exec.drain()
        XCTAssertEqual(h.controller.session?.id, nextID); XCTAssertEqual(h.controller.phase, .recording)
        XCTAssertEqual(detectorCounts(h), counts); XCTAssertNotNil(h.controller.lastError)
        h.controller.stopManually(); h.exec.drain()
    }
    func testAutomaticStopStillStopsRotatedSessionAndSleepWaitsForSaves() throws {
        for sleep in [false, true] {
            let h = try Harness(); start(h); h.controller.splitManually()
            if sleep { h.controller.willSleep() } else { h.detector.onStop?() }
            XCTAssertEqual(h.controller.phase, .saving); XCTAssertNil(h.controller.session)
            XCTAssertEqual(h.controller.pendingSaves.count, 2)
            h.exec.drain(); XCTAssertEqual(h.controller.phase, .idle)
            XCTAssertEqual(h.detector.suppresses, 0)
        }
    }
    func testTitleNeedsTwentySecondsAndWritesNewTitleAndReason() throws {
        let h = try Harness(); h.title = "A — Яндекс Телемост"; start(h)
        let old = try XCTUnwrap(h.controller.session)
        poll(h, "B — Яндекс Телемост", after: 60)
        poll(h, "B", after: 10); XCTAssertEqual(h.controller.session?.id, old.id)
        poll(h, "B", after: 10)
        let next = try XCTUnwrap(h.controller.session)
        XCTAssertNotEqual(next.id, old.id); XCTAssertEqual(next.windowTitle, "B")
        XCTAssertEqual(next.split?.reason, .titleChanged)
        h.exec.drain(); XCTAssertEqual(try meta(old.directory).windowTitle, "A")
        h.controller.stopManually(); h.exec.drain(); XCTAssertEqual(try meta(next.directory).windowTitle, "B")
    }
    func testTransientTitleAndNilDoNotSplitAndEarlyOrUnknownTitleRefines() throws {
        let h = try Harness(); h.title = nil; start(h)
        let old = try XCTUnwrap(h.controller.session)
        poll(h, "A", after: 10)
        XCTAssertEqual(try info(old.directory).windowTitle, "A")
        poll(h, "B", after: 10); XCTAssertEqual(h.controller.session?.windowTitle, "B")
        poll(h, "C", after: 60); poll(h, "B", after: 10)
        poll(h, "Zoom Meeting", after: 10); poll(h, "B", after: 10)
        XCTAssertEqual(h.controller.session?.id, old.id)
        h.controller.stopManually(); h.exec.drain(); XCTAssertEqual(try meta(old.directory).windowTitle, "B")
    }
    func testServiceTitleBetweenSameMeetingDoesNotSplit() throws {
        let h = try Harness(); h.title = "A — Yandex Telemost"; start(h)
        let old = try XCTUnwrap(h.controller.session)
        poll(h, "A", after: 60)
        for service in ["Yandex Telemost", "zoom floating video window", "Here\u{2019}s a recap of your meeting"] {
            poll(h, service, after: 10); poll(h, service, after: 10); poll(h, service, after: 10)
            poll(h, "A — Yandex Telemost", after: 10)
        }
        XCTAssertEqual(h.controller.session?.id, old.id)
        XCTAssertEqual(h.controller.session?.windowTitle, "A")
        h.controller.stopManually(); h.exec.drain(); XCTAssertEqual(try meta(old.directory).windowTitle, "A")
    }
    func testManualAndDisabledMonitoringNeverPollAndTimerEndsOnStop() throws {
        for manual in [true, false] {
            let h = try Harness(); h.settings.splitOnTitleChange = manual; start(h, manual: manual)
            let reads = h.titleReads
            XCTAssertFalse(h.controller.isMonitoringTitles)
            poll(h, "Other", after: 120); XCTAssertEqual(h.titleReads, reads)
            if !manual {
                h.settings.splitOnTitleChange = true; h.controller.settingsChanged()
                XCTAssertTrue(h.controller.isMonitoringTitles)
            }
            h.controller.stopManually(); XCTAssertFalse(h.controller.isMonitoringTitles); h.exec.drain()
        }
        let defaults = DiagnosticPreferences(); AppSettings.registerDefaults(preferences: defaults)
        XCTAssertTrue(defaults.bool(forKey: Keys.splitOnTitleChange))
    }
    func testSplitFromIdleAndBusyStates() throws {
        let h = try Harness()
        h.controller.splitManually(); XCTAssertTrue(h.captures.isEmpty)
        h.boot(); h.controller.splitManually()
        XCTAssertTrue(h.controller.session?.manual == true)
        h.controller.stopManually(); h.controller.splitManually()
        XCTAssertEqual(h.captures.count, 1); h.exec.drain()
    }
    func testRecoveryRebuildsMetaWithRefinedTitleAndSplitLinks() throws {
        let h = try Harness()
        let directory = try h.makeRecording("20261214-120000-part")
        let split = RecordingSplit(reason: .titleChanged, previousID: "previous", nextID: "next")
        try JSONFile.write(SessionInfo(app: "us.zoom.xos", appName: "Zoom", windowTitle: "Уточнённая встреча", split: split),
                           to: directory.appendingPathComponent("session.json"))
        h.boot()
        XCTAssertEqual(try meta(directory).split, split)
        XCTAssertEqual(try meta(directory).windowTitle, "Уточнённая встреча")
        XCTAssertEqual(h.queue.enqueued, [directory.lastPathComponent])
        let legacy = try JSONDecoder().decode(SessionInfo.self, from: Data(#"{"app":"manual","app_name":"Вручную","window_title":null}"#.utf8))
        XCTAssertNil(legacy.split)
    }
    func testURLAndControlSplitRoutingAndLegacyCapability() throws {
        XCTAssertEqual(URLCommand.parse("CALLRECORDER://SPLIT/"), .split)
        XCTAssertNil(URLCommand.parse("callrecorder://split?x=1"))
        let target = FakeURLTarget(), router = URLCommandRouter(target: target, enabled: { true }, log: { _, _ in })
        XCTAssertEqual(router.handle("callrecorder://split"), .startedFromIdle)
        XCTAssertEqual(router.handle("callrecorder://split"), .split); XCTAssertEqual(target.splits, 1)
        for phase in [RecorderController.Phase.saving, .recovering] {
            target.urlPhase = phase; XCTAssertEqual(router.handle("callrecorder://split"), .ignoredBusy)
        }
        let disabled = URLCommandRouter(target: target, enabled: { false }, log: { _, _ in })
        XCTAssertEqual(disabled.handle("callrecorder://split"), .ignoredDisabled)
        let h = try Harness(); start(h)
        let realRouter = URLCommandRouter(target: AppURLTarget(controller: h.controller, showControl: {}), enabled: { true }, log: { _, _ in })
        let old = h.controller.session?.id
        XCTAssertEqual(realRouter.handle("callrecorder://split"), .split)
        XCTAssertNotEqual(h.controller.session?.id, old); XCTAssertFalse(h.controller.session!.manual)
        XCTAssertTrue(ControlStatus.make(from: h.controller, autoRecord: true, hotkeys: true).canSplit)
        XCTAssertFalse(ControlStatus(dictionary: ["phase": "recording"])!.canSplit)
        h.controller.stopManually(); h.exec.drain()
    }
    func testPublicEventsSplitStopStartAndSavedUseCorrectIDs() throws {
        let h = try Harness(); start(h)
        let publisher = PublicStatusPublisher(root: h.root, prefs: DiagnosticPreferences(values: [Keys.publicStatus: true]),
            input: { PublicInput.from(h.controller, autoRecord: true) }, now: { h.clock }, notify: nil)
        publisher.observe(); publisher.start()
        defer { publisher.stop() }
        let first = h.controller.session!.id
        h.controller.splitManually()
        let second = h.controller.session!.id
        var events = try String(contentsOf: publisher.eventsURL).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(events.suffix(3).compactMap { $0["type"] as? String }, ["recording_split", "recording_stopped", "recording_started"])
        XCTAssertEqual(events[2]["reason"] as? String, "manual")
        XCTAssertEqual(events[2]["from_id"] as? String, first); XCTAssertEqual(events[2]["to_id"] as? String, second)
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: publisher.statusURL)) as? [String: Any])
        XCTAssertEqual((status["recording"] as? [String: Any])?["id"] as? String, second)
        h.exec.drain()
        h.controller.stopManually(); h.exec.drain(); publisher.update(); publisher.update()
        events = try String(contentsOf: publisher.eventsURL).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(events.filter { $0["type"] as? String == "saved" }.compactMap { $0["id"] as? String }, [first, second])
    }
}
