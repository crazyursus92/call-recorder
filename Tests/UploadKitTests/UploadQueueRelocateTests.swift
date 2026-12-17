import XCTest
import ProcessingLock
@testable import UploadKit

/// Перенос папки записей и выключение выгрузки.
final class UploadQueueRelocateTests: XCTestCase {
    var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("uploadkit-relocate-" + UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func makeQueue(_ fake: FakeTransport) -> UploadQueue {
        let clock = TestClock()
        return UploadQueue(root: root, config: { (testConfig(), testCredentials()) }, transport: fake, now: { clock.date() })
    }

    private func status(_ q: UploadQueue, _ id: String) -> UploadItemStatus? { q.statuses().first { $0.recordingId == id } }

    /// Записанная в очередь запись перенесена до старта: выгрузка идёт из новой папки, upload.json — там же.
    func testRelocateBeforeStartUploadsFromNewFolder() async throws {
        let id = "20261210-100000-aaaa"
        let dir = try makeRecording(root: root, id: id, micSize: 100, systemSize: 200)
        let newFolder = root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: newFolder, withIntermediateDirectories: true)
        let fake = FakeTransport()
        let q = makeQueue(fake)
        q.enqueue(recordingDirectory: dir, recordingId: id)

        XCTAssertTrue(q.hold(recordingId: id))
        let target = newFolder.appendingPathComponent(id)
        try FileManager.default.moveItem(at: dir, to: target)
        q.enqueue(recordingDirectory: target, recordingId: "other-trigger-prune")   // prune не должен выкинуть удержанную
        XCTAssertNotNil(status(q, id), "удержанная запись осталась в очереди, хотя старого каталога нет")
        q.relocate(recordingId: id, to: target)

        let disk = try XCTUnwrap(AtomicJSON.read(QueueFile.self, from: root.appendingPathComponent("upload-queue.json")))
        XCTAssertEqual(disk.items.first { $0.recordingId == id }?.directory, target.path)

        q.start()
        let ok = await waitUntil { self.status(q, id)?.state == .done }
        await q.stop()
        XCTAssertTrue(ok, "\(String(describing: status(q, id)))")
        XCTAssertEqual(fake.calls.filter { $0.op == "put" && $0.key.contains(id) }.count, 3)
        let progress = AtomicJSON.read(RecordingProgress.self, from: target.appendingPathComponent("upload.json"))
        XCTAssertNotNil(progress?.uploadedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    /// Пока файл выгружается, удержать запись нельзя; воркер не берёт удержанную запись.
    func testHoldRefusedWhileUploadingAndHeldIsSkipped() async throws {
        let busy = "20261210-110000-bbbb", held = "20261210-120000-cccc"
        let busyDir = try makeRecording(root: root, id: busy, micSize: 10, systemSize: 10)
        let heldDir = try makeRecording(root: root, id: held, micSize: 10, systemSize: 10)
        let gate = DispatchSemaphore(value: 0)
        let fake = FakeTransport()
        fake.onPut = { key in
            if key.hasSuffix("\(busy)/mic.m4a") { gate.wait() }
            return "\"e\""
        }
        let q = makeQueue(fake)
        q.enqueue(recordingDirectory: busyDir, recordingId: busy)
        q.enqueue(recordingDirectory: heldDir, recordingId: held)
        XCTAssertTrue(q.hold(recordingId: held))
        q.start()
        let uploading = await waitUntil { self.status(q, busy)?.state == .uploading }
        XCTAssertTrue(uploading)
        XCTAssertFalse(q.hold(recordingId: busy), "файл выгружается — переносить нельзя")
        gate.signal()
        let busyDone = await waitUntil { self.status(q, busy)?.state == .done }
        XCTAssertTrue(busyDone)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(fake.calls.contains { $0.key.contains(held) }, "удержанную запись воркер не трогает")
        q.release(recordingId: held)
        let heldDone = await waitUntil { self.status(q, held)?.state == .done }
        await q.stop()
        XCTAssertTrue(heldDone)
    }

    /// Пользователь отказался выгружать прошлые записи: они уходят из очереди, upload.json не трогается.
    func testDiscardRemovesEntries() throws {
        let a = "20261201-100000-aaaa", b = "20261212-100000-bbbb"
        let q = makeQueue(FakeTransport())
        q.enqueue(recordingDirectory: try makeRecording(root: root, id: a, micSize: 1, systemSize: 1), recordingId: a)
        q.enqueue(recordingDirectory: try makeRecording(root: root, id: b, micSize: 1, systemSize: 1), recordingId: b)
        q.discard(recordingIds: [a])
        XCTAssertEqual(q.statuses().map(\.recordingId), [b])
        let disk = try XCTUnwrap(AtomicJSON.read(QueueFile.self, from: root.appendingPathComponent("upload-queue.json")))
        XCTAssertEqual(disk.items.map(\.recordingId), [b])
    }

    /// Выключили выгрузку: воркер встаёт, новые записи не выгружаются; включили — продолжает.
    func testSuspendStopsWorkerAndStartResumes() async throws {
        let first = "20261210-130000-dddd", second = "20261210-140000-eeee"
        let fake = FakeTransport()
        let q = makeQueue(fake)
        q.enqueue(recordingDirectory: try makeRecording(root: root, id: first, micSize: 1, systemSize: 1), recordingId: first)
        q.start()
        let firstDone = await waitUntil { self.status(q, first)?.state == .done }
        XCTAssertTrue(firstDone)
        q.suspend()
        q.enqueue(recordingDirectory: try makeRecording(root: root, id: second, micSize: 1, systemSize: 1), recordingId: second)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(fake.calls.contains { $0.key.contains(second) })
        q.start()
        let secondDone = await waitUntil { self.status(q, second)?.state == .done }
        await q.stop()
        XCTAssertTrue(secondDone)
    }

    /// Чистка по сроку хранения — в выбранной пользователем папке.
    func testCleanupInCustomFolder() throws {
        let folder = root.appendingPathComponent("custom", isDirectory: true)
        let dir = folder.appendingPathComponent("20261101-100000-ffff")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var p = RecordingProgress(recordingId: dir.lastPathComponent)
        p.state = .done
        p.uploadedAt = Date(timeIntervalSince1970: 1_764_800_000 - 30 * 86_400)
        try AtomicJSON.write(p, to: dir.appendingPathComponent("upload.json"))
        let q = makeQueue(FakeTransport())
        do {
            let lock = try RecordingProcessingLock(directory: dir)
            q.cleanup(retentionDays: 7, recordings: folder)
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
            withExtendedLifetime(lock) {}
        }
        q.cleanup(retentionDays: 7, recordings: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }
}
