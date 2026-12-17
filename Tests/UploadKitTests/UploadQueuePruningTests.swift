import XCTest
import Darwin
@testable import UploadKit

final class UploadQueuePruningTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["CALLRECORDER_HOME"]))
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private func queue(_ fake: FakeTransport, configured: Bool = true) -> UploadQueue {
        UploadQueue(root: root, config: { configured ? (testConfig(), testCredentials()) : nil }, transport: fake, now: { Date() })
    }
    private func diskIDs() throws -> [String] {
        try XCTUnwrap(AtomicJSON.read(QueueFile.self, from: root.appendingPathComponent("upload-queue.json"))).items.map(\.recordingId)
    }
    func testPruningBatchMetricsAndNoPeriodicWake() async throws {
        let entries = (0..<9).map { index in
            QueueEntry(recordingId: "20261209-15000\(index)-gone",
                       directory: root.appendingPathComponent("recordings/missing-\(index)").path, enqueuedAt: Date())
        }
        try AtomicJSON.write(QueueFile(items: entries), to: root.appendingPathComponent("upload-queue.json"))
        func cpu() -> Double {
            var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)/1e6
        }
        func footprint() -> UInt64 {
            var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
            }
            return result == KERN_SUCCESS ? info.phys_footprint : 0
        }
        let q = queue(FakeTransport(), configured: false)
        let before = footprint(), started = ProcessInfo.processInfo.systemUptime, used = cpu()
        q.start(); addTeardownBlock { await q.stop() }
        print("prune9 wall_ms=\((ProcessInfo.processInfo.systemUptime-started)*1000) cpu_ms=\((cpu()-used)*1000) footprint_before=\(before) footprint_after=\(footprint())")
        XCTAssertTrue(q.statuses().isEmpty); XCTAssertTrue(try diskIDs().isEmpty)
        let parked = await waitUntil { q.decideCallCount() > 0 }; XCTAssertTrue(parked)
        let count = q.decideCallCount()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(q.decideCallCount(), count)
    }
    func testStartupPrunesMissingAndUploadedWithoutConfigOrChangingDirectories() async throws {
        let completed = try makeRecording(root: root, id: "20261209-100000-done", micSize: 16, systemSize: 16)
        let pending = try makeRecording(root: root, id: "20261209-100001-wait", micSize: 16, systemSize: 16)
        let missing = root.appendingPathComponent("recordings/20261209-100002-gone")
        var progress = RecordingProgress(recordingId: completed.lastPathComponent)
        progress.uploadedAt = Date() // даже если state на диске остался pending
        try AtomicJSON.write(progress, to: completed.appendingPathComponent("upload.json"))
        let before = try Data(contentsOf: completed.appendingPathComponent("upload.json"))
        let entries = [completed, missing, pending].map { QueueEntry(recordingId: $0.lastPathComponent, directory: $0.path, enqueuedAt: Date()) }
        try AtomicJSON.write(QueueFile(items: entries), to: root.appendingPathComponent("upload-queue.json"))
        let originalQueue = try Data(contentsOf: root.appendingPathComponent("upload-queue.json"))
        let fake = FakeTransport(), q = queue(fake, configured: false)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("upload-queue.json")), originalQueue, "init не пишет из процесса настроек")
        q.start(); addTeardownBlock { await q.stop() }
        XCTAssertEqual(q.statuses().map(\.recordingId), [pending.lastPathComponent])
        XCTAssertEqual(try diskIDs(), [pending.lastPathComponent]); XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertEqual(try Data(contentsOf: completed.appendingPathComponent("upload.json")), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completed.appendingPathComponent("mic.m4a").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }
    func testDeletedDirectoryDuringBackoffIsRemovedOnRetry() async throws {
        let id = "20261209-110000-gone", dir = try makeRecording(root: root, id: "20261209-110000-gone", micSize: 16, systemSize: 16)
        let fake = FakeTransport(); fake.onPut = { _ in throw networkError() }
        let q = queue(fake); q.enqueue(recordingDirectory: dir, recordingId: id); q.start()
        addTeardownBlock { await q.stop() }
        let waiting = await waitUntil { q.statuses().first?.state == .waitingRetry }; XCTAssertTrue(waiting)
        let requests = fake.calls.count
        try FileManager.default.removeItem(at: dir); q.retryNow()
        XCTAssertTrue(q.statuses().isEmpty); XCTAssertTrue(try diskIDs().isEmpty)
        XCTAssertEqual(fake.calls.count, requests); XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }
    func testDeletedDuringRequestDoesNotBecomeRetryError() async throws {
        let dir = try makeRecording(root: root, id: "20261209-110001-gone", micSize: 16, systemSize: 16)
        let fake = FakeTransport(); fake.onPut = { _ in try FileManager.default.removeItem(at: dir); throw networkError() }
        let q = queue(fake); q.enqueue(recordingDirectory: dir, recordingId: dir.lastPathComponent); q.start()
        addTeardownBlock { await q.stop() }
        let removed = await waitUntil { q.statuses().isEmpty }; XCTAssertTrue(removed)
        XCTAssertTrue(try diskIDs().isEmpty); XCTAssertEqual(fake.calls.count, 1)
    }
    func testMissingSingleTrackKeepsExistingDirectoryInQueue() async throws {
        let dir = try makeRecording(root: root, id: "20261209-120000-part", micSize: 16, systemSize: 16)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("mic.m4a"))
        let q = queue(FakeTransport()); q.enqueue(recordingDirectory: dir, recordingId: dir.lastPathComponent); q.start()
        addTeardownBlock { await q.stop() }
        let waiting = await waitUntil { q.statuses().first?.state == .waitingRetry }; XCTAssertTrue(waiting)
        XCTAssertEqual(try diskIDs(), [dir.lastPathComponent])
        XCTAssertTrue(q.statuses().first?.lastError?.contains("mic.m4a") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
    }
    func testFreshUploadedMarkerOverridesStaleMemory() async throws {
        let dir = try makeRecording(root: root, id: "20261209-130000-done", micSize: 16, systemSize: 16)
        let fake = FakeTransport(), q = queue(fake, configured: false)
        q.enqueue(recordingDirectory: dir, recordingId: dir.lastPathComponent)
        var progress = RecordingProgress(recordingId: dir.lastPathComponent); progress.uploadedAt = Date()
        try AtomicJSON.write(progress, to: dir.appendingPathComponent("upload.json"))
        q.start(); addTeardownBlock { await q.stop() }
        XCTAssertTrue(q.statuses().isEmpty); XCTAssertTrue(try diskIDs().isEmpty); XCTAssertTrue(fake.calls.isEmpty)
    }
    func testCompletionLeavesDiskQueueAndBoundsInMemoryHistory() async throws {
        let fake = FakeTransport(), q = queue(fake); q.start(); addTeardownBlock { await q.stop() }
        for index in 0..<5 {
            let id = "20261209-14000\(index)-done", dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
            q.enqueue(recordingDirectory: dir, recordingId: id)
            let done = await waitUntil { q.statuses().contains { $0.recordingId == id && $0.state == .done } }; XCTAssertTrue(done)
            XCTAssertTrue(try diskIDs().isEmpty)
            XCTAssertNotNil(AtomicJSON.read(RecordingProgress.self, from: dir.appendingPathComponent("upload.json"))?.uploadedAt)
        }
        XCTAssertEqual(q.statuses().count, 3)
        await q.stop()
        let restarted = queue(FakeTransport()); restarted.start(); addTeardownBlock { await restarted.stop() }
        XCTAssertTrue(restarted.statuses().isEmpty)
    }
}
