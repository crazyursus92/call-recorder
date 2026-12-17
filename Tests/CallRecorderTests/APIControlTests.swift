import XCTest
import APIKit
@testable import CallRecorder

@MainActor
final class APIControlTests: XCTestCase {
    private func make(_ h: Harness, previous: URL? = nil, settle: TimeInterval = 0.1) -> RecorderAPIControl {
        RecorderAPIControl(controller: h.controller, autoRecord: { false }, previousFolder: { previous },
                           appVersion: "9.9", settle: settle, saveWait: 0.1)
    }

    func testRecoveringAndSavingAreBusy() async throws {
        let h = try Harness()
        let api = make(h)
        for command in [APICommand.start, .stop, .split] {
            let r = await api.perform(command)
            XCTAssertEqual(r.outcome, .busy)
            XCTAssertEqual(r.status.state, .recovering)
        }
        h.boot()
        _ = await api.perform(.start)
        _ = await api.perform(.stop)
        let r = await api.perform(.start)
        XCTAssertEqual(r.outcome, .busy)
        XCTAssertEqual(r.status.state, .saving)
        XCTAssertEqual(h.captures.count, 1)
    }

    func testQueuedCommandIsDroppedWhenCancelled() async throws {
        let h = try Harness()
        h.boot()
        let api = make(h, settle: 0.4)
        let start = Task { await api.perform(.start) }
        try await Task.sleep(nanoseconds: 100_000_000)
        let stop = Task { await api.perform(.stop) }
        try await Task.sleep(nanoseconds: 50_000_000)
        stop.cancel()
        _ = await start.value
        let r = await stop.value
        XCTAssertFalse(r.changed)
        XCTAssertTrue(h.controller.isRecording, "отменённая команда не остановила запись")
    }

    func testStopReportsFailedSave() async throws {
        let h = try Harness()
        h.boot()
        let api = RecorderAPIControl(controller: h.controller, autoRecord: { false }, previousFolder: { nil }, settle: 0.05)
        _ = await api.perform(.start)
        try FileManager.default.removeItem(at: h.recordings)   // meta.json записать некуда
        let stop = Task { await api.perform(.stop) }
        try await Task.sleep(nanoseconds: 100_000_000)
        h.exec.drain()
        let r = await stop.value
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertNotNil(r.status.error)
    }

    func testCommandsAreIdempotent() async throws {
        let h = try Harness()
        h.boot()
        let api = make(h)
        var r = await api.perform(.stop)
        XCTAssertEqual(r.outcome, .notRecording)
        r = await api.perform(.split)
        XCTAssertEqual(r.outcome, .notRecording)
        XCTAssertTrue(h.captures.isEmpty, "split в простое запись не начинает")

        r = await api.perform(.start)
        XCTAssertEqual(r.outcome, .started)
        XCTAssertTrue(r.changed)
        XCTAssertEqual(r.status.recording?.manual, true)
        XCTAssertEqual(r.status.appVersion, "9.9")
        let first = r.status.recording?.id

        r = await api.perform(.start)
        XCTAssertEqual(r.outcome, .alreadyRecording)
        XCTAssertFalse(r.changed)

        r = await api.perform(.split)
        XCTAssertEqual(r.outcome, .split)
        XCTAssertNotEqual(r.status.recording?.id, first)

        r = await api.perform(.stop)
        XCTAssertEqual(r.outcome, .stopped)
        XCTAssertEqual(r.status.state, .saving)
        h.exec.drain()
        let status = await api.status()
        XCTAssertEqual(status.state, .idle)
        XCTAssertNotNil(status.lastRecordingID)
        XCTAssertNil(status.recording)
    }

    func testSynchronousStartAndSplitFailure() async throws {
        let h = try Harness()
        h.boot()
        let api = make(h)
        h.failNextStart = true
        var r = await api.perform(.start)
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertFalse(r.changed)
        XCTAssertNotNil(r.status.error)

        _ = await api.perform(.start)
        h.failNextStart = true
        r = await api.perform(.split)
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertEqual(r.status.state, .recording)
    }

    func testCaptureFailingRightAfterStart() async throws {
        let h = try Harness()
        h.boot()
        let api = make(h, settle: 1)
        let task = Task { await api.perform(.start) }
        while h.captures.isEmpty { await Task.yield() }
        h.captures[0].onError?(FakeCapture.Boom())
        let r = await task.value
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertTrue(r.status.error?.contains("boom") ?? false)
    }

    func testParallelCommandsDoNotMix() async throws {
        let h = try Harness()
        h.boot()
        let api = make(h, settle: 0.2)
        let start = Task { await api.perform(.start) }
        while h.captures.isEmpty { await Task.yield() }
        let stop = Task { await api.perform(.stop) }
        let first = await start.value, second = await stop.value
        XCTAssertEqual(first.outcome, .started)
        XCTAssertEqual(first.status.state, .recording, "stop не вклинился в start")
        XCTAssertEqual(second.outcome, .stopped)
    }

    func testStopsAutoRecordingLikeButton() async throws {
        let h = try Harness()
        h.settings.autoRecord = true
        h.boot()
        h.detector.onStart?(h.client)
        let r = await make(h).perform(.stop)
        XCTAssertEqual(r.outcome, .stopped)
        XCTAssertEqual(h.detector.suppresses, 1)
    }

    func testFoldersAndErrorWithoutPaths() async throws {
        let h = try Harness()
        h.settings.recordingsFolder = h.root.appendingPathComponent("нет такого диска")
        h.boot()
        let previous = h.root.appendingPathComponent("old")
        let api = make(h, previous: previous)
        let folders = await api.recordingFolders()
        XCTAssertEqual(folders.map(\.lastPathComponent), ["нет такого диска", "old"])
        let r = await api.perform(.start)
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertFalse(r.status.error?.contains("такого") ?? true)
    }
}
