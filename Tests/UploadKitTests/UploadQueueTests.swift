import XCTest
@testable import UploadKit

final class UploadQueueTests: XCTestCase {
    var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("uploadkit-tests-" + UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func makeQueue(fake: FakeTransport, clock: TestClock,
                           config: @escaping @Sendable () -> (S3Config, S3Credentials)? = { (testConfig(), testCredentials()) }) -> UploadQueue {
        UploadQueue(root: root, config: config, transport: fake, now: { clock.date() })
    }

    private func state(_ queue: UploadQueue, _ id: String) -> UploadItemStatus? {
        queue.statuses().first { $0.recordingId == id }
    }

    func testOrderSmallFilesAndUploadedAt() async throws {
        let id = "20261204-143012-ab12"
        let dir = try makeRecording(root: root, id: id, micSize: 1024, systemSize: 2048)
        let fake = FakeTransport()
        fake.onPut = { key in
            if key.hasSuffix("meta.json") {
                // meta.json строго после подтверждения обеих дорожек
                let puts = fake.calls.filter { $0.op == "put" }.map(\.key)
                guard puts.contains(where: { $0.hasSuffix("mic.m4a") }),
                      puts.contains(where: { $0.hasSuffix("system.m4a") }) else {
                    throw S3Error(statusCode: 500, code: "OrderViolation", message: nil, underlying: nil)
                }
            }
            return "\"etag\""
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let ok = await waitUntil { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok, "статус: \(String(describing: self.state(queue, id)))")
        await queue.stop()

        let puts = fake.calls.filter { $0.op == "put" }.map(\.key)
        XCTAssertEqual(puts, [
            "calls/2026/12/04/\(id)/mic.m4a",
            "calls/2026/12/04/\(id)/system.m4a",
            "calls/2026/12/04/\(id)/meta.json",
        ])
        let status = try XCTUnwrap(state(queue, id))
        XCTAssertEqual(status.bytesSent, status.bytesTotal)
        XCTAssertNil(status.lastError)
        let progress = try XCTUnwrap(AtomicJSON.read(RecordingProgress.self,
                                                     from: dir.appendingPathComponent("upload.json")))
        XCTAssertNotNil(progress.uploadedAt)
    }

    func testMultipartPartsAndSizes() async throws {
        let id = "20261204-150000-cd34"
        let part = Int(UploadQueue.partSize)
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: part + 1024)
        let fake = FakeTransport()
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let ok = await waitUntil(timeout: 30) { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok, "статус: \(String(describing: self.state(queue, id)))")
        await queue.stop()

        let systemKey = "calls/2026/12/04/\(id)/system.m4a"
        let ops = fake.calls.filter { $0.key == systemKey }
        XCTAssertEqual(ops.map(\.op), ["create", "part", "part", "complete"])
        XCTAssertEqual(ops[1].part, 1)
        XCTAssertEqual(ops[1].bytes, part)
        XCTAssertEqual(ops[2].part, 2)
        XCTAssertEqual(ops[2].bytes, 1024)
        // файлы до 8 МиБ — PutObject
        XCTAssertTrue(fake.calls.contains { $0.op == "put" && $0.key.hasSuffix("mic.m4a") })
    }

    func testOptionalSpeakersUploadBeforeMetaAndSkipWhenAbsent() async throws {
        for present in [false, true] {
            let id = "20261208-100000-sp\(present ? "01" : "02")"
            let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
            if present { try Data("{\"schema\":1,\"app\":\"zoom\",\"samples\":[]}".utf8).write(to: dir.appendingPathComponent("speakers.json")) }
            let fake = FakeTransport(), clock = TestClock()
            let queue = makeQueue(fake: fake, clock: clock)
            queue.enqueue(recordingDirectory: dir, recordingId: id); queue.start()
            let done = await waitUntil { self.state(queue, id)?.state == .done }; XCTAssertTrue(done)
            await queue.stop()
            XCTAssertEqual(fake.calls.filter { $0.op == "put" }.map { String($0.key.split(separator: "/").last!) },
                           present ? ["mic.m4a", "system.m4a", "speakers.json", "meta.json"] : ["mic.m4a", "system.m4a", "meta.json"])
        }
    }

    func testSpeakersReuploadedWhenDestinationChangesBeforeMeta() async throws {
        let id = "20261208-100000-sp03", dir = try makeRecording(root: root, id: "20261208-100000-sp03", micSize: 16, systemSize: 16)
        try Data("{}".utf8).write(to: dir.appendingPathComponent("speakers.json"))
        final class Box: @unchecked Sendable { var config = testConfig() }
        let box = Box(), fake = FakeTransport(), clock = TestClock()
        var fail = true
        fake.onPut = { key in
            if key.hasSuffix("meta.json"), fail { fail = false; throw networkError() }
            return "etag"
        }
        let queue = makeQueue(fake: fake, clock: clock, config: { (box.config, testCredentials()) })
        queue.enqueue(recordingDirectory: dir, recordingId: id); queue.start()
        let waiting = await waitUntil { self.state(queue, id)?.state == .waitingRetry }; XCTAssertTrue(waiting)
        box.config.bucket = "bucket-b"; queue.retryNow()
        let done = await waitUntil { self.state(queue, id)?.state == .done }; XCTAssertTrue(done)
        await queue.stop()
        XCTAssertEqual(fake.calls.filter { $0.bucket == "bucket-b" && $0.op == "put" }.map { String($0.key.split(separator: "/").last!) },
                       ["mic.m4a", "system.m4a", "speakers.json", "meta.json"])
        XCTAssertEqual(fake.calls.filter { $0.op == "put" && $0.key.hasSuffix("speakers.json") }.count, 2)
    }

    func testRetryResumesWithoutReuploadingDonePart() async throws {
        let id = "20261204-160000-ef56"
        let part = Int(UploadQueue.partSize)
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: part + 1024)
        let fake = FakeTransport()
        var failedOnce = false
        fake.onPart = { _, n in
            if n == 2 && !failedOnce {
                failedOnce = true
                throw networkError()
            }
            return "\"part-\(n)\""
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let waiting = await waitUntil { self.state(queue, id)?.state == .waitingRetry }
        XCTAssertTrue(waiting)
        let status = try XCTUnwrap(state(queue, id))
        XCTAssertEqual(status.attempts, 1)
        let retryAt = try XCTUnwrap(status.nextRetryAt)
        XCTAssertEqual(retryAt.timeIntervalSince(clock.date()), 2, accuracy: 0.01)

        clock.advance(2.5)
        queue.wakeWorker()
        let ok = await waitUntil(timeout: 30) { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok, "статус: \(String(describing: self.state(queue, id)))")
        await queue.stop()

        let part1Calls = fake.calls.filter { $0.op == "part" && $0.part == 1 }
        XCTAssertEqual(part1Calls.count, 1, "готовая часть не должна отправляться повторно")
        XCTAssertEqual(fake.calls.filter { $0.op == "complete" }.count, 1)
    }

    func testRestartResumesFromDisk() async throws {
        let id = "20261204-170000-gh78"
        let part = Int(UploadQueue.partSize)
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: part + 1024)
        let fake = FakeTransport()
        var failedOnce = false
        fake.onPart = { _, n in
            if n == 2 && !failedOnce {
                failedOnce = true
                throw networkError()
            }
            return "\"part-\(n)\""
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let waiting = await waitUntil { self.state(queue, id)?.state == .waitingRetry }
        XCTAssertTrue(waiting)
        await queue.stop()

        // Новый процесс: новая очередь на тот же root, чистый транспорт.
        let fake2 = FakeTransport()
        let queue2 = makeQueue(fake: fake2, clock: clock)
        queue2.start()
        // Сохранённый backoff переживает перезапуск — двигаем часы.
        clock.advance(2.5)
        queue2.wakeWorker()
        let ok = await waitUntil(timeout: 30) { self.state(queue2, id)?.state == .done }
        XCTAssertTrue(ok, "статус: \(String(describing: self.state(queue2, id)))")
        await queue2.stop()

        XCTAssertFalse(fake2.calls.contains { $0.op == "part" && $0.part == 1 },
                       "часть 1 уже подтверждена на диске — повтор не нужен")
        XCTAssertTrue(fake2.calls.contains { $0.op == "part" && $0.part == 2 })
        XCTAssertTrue(fake2.calls.contains { $0.op == "complete" })
        XCTAssertFalse(fake2.calls.contains { $0.op == "put" && $0.key.hasSuffix("mic.m4a") })
        XCTAssertTrue(fake2.calls.contains { $0.op == "put" && $0.key.hasSuffix("meta.json") })
    }

    func testNoSuchUploadRestartsMultipart() async throws {
        let id = "20261204-180000-ij90"
        let part = Int(UploadQueue.partSize)
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: part + 1024)
        let fake = FakeTransport()
        var noSuchOnce = false
        fake.onPart = { _, n in
            if n == 2 && !noSuchOnce {
                noSuchOnce = true
                throw S3Error(statusCode: 404, code: "NoSuchUpload",
                              message: "The specified upload does not exist", underlying: nil)
            }
            return "\"part-\(n)\""
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let ok = await waitUntil(timeout: 30) { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok, "статус: \(String(describing: self.state(queue, id)))")
        await queue.stop()
        XCTAssertEqual(fake.calls.filter { $0.op == "create" }.count, 2, "NoSuchUpload → новый multipart")
        XCTAssertEqual(fake.calls.filter { $0.op == "complete" }.count, 1)
    }

    func testAuthFailureFailedThenManualRetry() async throws {
        let id = "20261204-190000-kl12"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        let fake = FakeTransport()
        fake.onPut = { _ in
            throw S3Error(statusCode: 403, code: "AccessDenied", message: "Access Denied", underlying: nil)
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let failed = await waitUntil { self.state(queue, id)?.state == .failed }
        XCTAssertTrue(failed)
        let status = try XCTUnwrap(state(queue, id))
        let lastError = try XCTUnwrap(status.lastError)
        XCTAssertTrue(lastError.contains("авторизац"), "непонятная ошибка: \(lastError)")
        XCTAssertNil(status.nextRetryAt)

        // Никаких автоматических повторов даже спустя час.
        let callsBefore = fake.calls.count
        clock.advance(3600)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(fake.calls.count, callsBefore)
        XCTAssertEqual(state(queue, id)?.state, .failed)

        fake.onPut = nil
        queue.retryNow()
        let ok = await waitUntil { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok)
        await queue.stop()
    }

    func testNoConfigWaitsThenUploads() async throws {
        let id = "20261204-200000-mn34"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        final class Box: @unchecked Sendable {
            var value: (S3Config, S3Credentials)?
        }
        let box = Box()
        let fake = FakeTransport()
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock, config: { box.value })
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(state(queue, id)?.state, .pending)
        XCTAssertTrue(fake.calls.isEmpty)

        box.value = (testConfig(), testCredentials())
        queue.configChanged()
        let ok = await waitUntil { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok)
        await queue.stop()
    }

    func testEnqueueIdempotentAndDoneSurvivesRestart() async throws {
        let id = "20261204-210000-op56"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        let fake = FakeTransport()
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        XCTAssertEqual(queue.statuses().count, 1)
        queue.start()
        let ok = await waitUntil { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok)
        await queue.stop()

        let fake2 = FakeTransport()
        let queue2 = makeQueue(fake: fake2, clock: clock)
        queue2.start()
        XCTAssertTrue(queue2.statuses().isEmpty, "завершённое хранится в upload.json, не в очереди")
        XCTAssertTrue(try XCTUnwrap(AtomicJSON.read(QueueFile.self, from: root.appendingPathComponent("upload-queue.json"))).items.isEmpty)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertTrue(fake2.calls.isEmpty, "завершённая запись не загружается заново")
        await queue2.stop()
    }

    func testBackoffDoublingAndCap() async throws {
        let id = "20261204-220000-qr78"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        let fake = FakeTransport()
        fake.onPut = { _ in throw networkError() }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        for n in 1...10 {
            let reached = await waitUntil { (self.state(queue, id)?.attempts ?? 0) >= n }
            XCTAssertTrue(reached, "попытка \(n) не наступила")
            let status = try XCTUnwrap(state(queue, id))
            let retryAt = try XCTUnwrap(status.nextRetryAt)
            let expected = min(pow(2.0, Double(n)), 600)
            XCTAssertEqual(retryAt.timeIntervalSince(clock.date()), expected, accuracy: 0.5)
            clock.advance(expected + 0.1)
            queue.wakeWorker()
        }
        await queue.stop()
    }

    func testRetryNowSkipsBackoff() async throws {
        let id = "20261204-230000-st90"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        let fake = FakeTransport()
        var failedOnce = false
        fake.onPut = { _ in
            if !failedOnce {
                failedOnce = true
                throw networkError()
            }
            return "\"etag\""
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let waiting = await waitUntil { self.state(queue, id)?.state == .waitingRetry }
        XCTAssertTrue(waiting)
        // Часы не двигаем: retryNow должен снять паузу немедленно.
        queue.retryNow()
        let ok = await waitUntil(timeout: 5) { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok)
        await queue.stop()
    }

    func testCleanupRetention() async throws {
        let clock = TestClock()
        let day: TimeInterval = 86400
        func makeDirWithUpload(_ id: String, uploadedAgo: TimeInterval?) throws -> URL {
            let dir = root.appendingPathComponent("recordings").appendingPathComponent(id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var p = RecordingProgress(recordingId: id)
            p.uploadedAt = uploadedAgo.map { clock.date().addingTimeInterval(-$0) }
            if p.uploadedAt != nil { p.state = .done }
            try AtomicJSON.write(p, to: dir.appendingPathComponent("upload.json"))
            return dir
        }
        let old = try makeDirWithUpload("20261101-100000-aaaa", uploadedAgo: 8 * day)
        let recent = try makeDirWithUpload("20261203-100000-bbbb", uploadedAgo: 1 * day)
        let notUploaded = try makeDirWithUpload("20261101-100000-cccc", uploadedAgo: nil)
        let oldNotQueued = try makeDirWithUpload("20261101-100000-dddd", uploadedAgo: 9 * day)

        let fake = FakeTransport()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: old, recordingId: "20261101-100000-aaaa")
        queue.enqueue(recordingDirectory: recent, recordingId: "20261203-100000-bbbb")
        queue.enqueue(recordingDirectory: notUploaded, recordingId: "20261101-100000-cccc")
        queue.cleanup(retentionDays: 7)

        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldNotQueued.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: notUploaded.path))
        XCTAssertFalse(queue.statuses().contains { $0.recordingId == "20261101-100000-aaaa" })
    }

    func testTestConnectionKey() async throws {
        let fake = FakeTransport()
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        try await queue.testConnection()
        let expected = "calls/_healthcheck/\(ProcessInfo.processInfo.hostName).txt"
        XCTAssertEqual(fake.calls.map(\.key), [expected])

        let noConfig = makeQueue(fake: FakeTransport(), clock: clock, config: { nil })
        do {
            try await noConfig.testConnection()
            XCTFail("ожидалась ошибка отсутствия конфига")
        } catch {}
    }

    func testInvalidConfigMarksFailedWithoutCrash() async throws {
        let id = "20261204-233000-uv12"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        final class Box: @unchecked Sendable {
            var config = S3Config(endpoint: URL(string: "https://s3.example.com")!,
                                  region: "us-east-1", bucket: "bucket", prefix: "/calls")
        }
        let box = Box()
        let fake = FakeTransport()
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock, config: { (box.config, testCredentials()) })
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let failed = await waitUntil { self.state(queue, id)?.state == .failed }
        XCTAssertTrue(failed, "статус: \(String(describing: self.state(queue, id)))")
        let lastError = try XCTUnwrap(state(queue, id)?.lastError)
        XCTAssertTrue(lastError.contains("Префикс"), "непонятная ошибка: \(lastError)")
        XCTAssertTrue(fake.calls.isEmpty, "с неверным конфигом запросов быть не должно")

        // Починили конфиг → configChanged сбрасывает failed в pending.
        box.config = S3Config(endpoint: URL(string: "https://s3.example.com")!,
                              region: "us-east-1", bucket: "bucket", prefix: "calls")
        queue.configChanged()
        let ok = await waitUntil { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok)
        await queue.stop()
    }

    func testConfigChangedResetsAuthFailed() async throws {
        let id = "20261204-234000-wx34"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        let fake = FakeTransport()
        fake.onPut = { _ in
            throw S3Error(statusCode: 403, code: "AccessDenied", message: "Access Denied", underlying: nil)
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let failed = await waitUntil { self.state(queue, id)?.state == .failed }
        XCTAssertTrue(failed)
        fake.onPut = nil
        queue.configChanged()
        let ok = await waitUntil { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok, "после смены кредов configChanged должен разбудить очередь")
        await queue.stop()
    }

    func testEnqueueBeforeStartPreservesDiskEntries() async throws {
        let idA = "20261204-235000-yz56"
        let idB = "20261204-235500-ab78"
        let dirA = try makeRecording(root: root, id: idA, micSize: 16, systemSize: 16)
        let dirB = try makeRecording(root: root, id: idB, micSize: 16, systemSize: 16)
        let clock = TestClock()
        let fake1 = FakeTransport()
        fake1.onPut = { _ in throw networkError() }
        let queue1 = makeQueue(fake: fake1, clock: clock)
        queue1.enqueue(recordingDirectory: dirA, recordingId: idA)
        queue1.start()
        let okA = await waitUntil { self.state(queue1, idA)?.state == .waitingRetry }
        XCTAssertTrue(okA)
        await queue1.stop()

        // Новый процесс: enqueue до start() не затирает незавершённую запись A.
        let fake2 = FakeTransport()
        let queue2 = makeQueue(fake: fake2, clock: clock)
        queue2.enqueue(recordingDirectory: dirB, recordingId: idB)
        let disk = try XCTUnwrap(AtomicJSON.read(QueueFile.self,
                                                 from: root.appendingPathComponent("upload-queue.json")))
        XCTAssertEqual(Set(disk.items.map(\.recordingId)), Set([idA, idB]))
        queue2.retryNow()
        queue2.start()
        let okB = await waitUntil { self.state(queue2, idB)?.state == .done && self.state(queue2, idA)?.state == .done }
        XCTAssertTrue(okB)
        XCTAssertEqual(state(queue2, idA)?.state, .done)
        XCTAssertTrue(fake2.calls.contains { $0.key.contains(idA) })
        XCTAssertTrue(fake2.calls.contains { $0.key.contains(idB) })
        await queue2.stop()
    }

    func testSecondInstanceTestConnectionDoesNotWriteDisk() async throws {
        let id = "20261204-236000-cd90"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        let clock = TestClock()
        let queue1 = makeQueue(fake: FakeTransport(), clock: clock)
        queue1.enqueue(recordingDirectory: dir, recordingId: id)
        let queueFile = root.appendingPathComponent("upload-queue.json")
        let before = try Data(contentsOf: queueFile)

        // Второй экземпляр на тот же root: init только читает, testConnection не пишет.
        let fake2 = FakeTransport()
        let queue2 = makeQueue(fake: fake2, clock: clock)
        try await queue2.testConnection()
        let after = try Data(contentsOf: queueFile)
        XCTAssertEqual(before, after, "очередь не должна меняться из второго процесса")
        XCTAssertEqual(fake2.calls.count, 1)
        XCTAssertEqual(queue2.statuses().map(\.recordingId), [id])

        // init не создаёт каталоги на диске.
        let absentRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("uploadkit-absent-" + UUID().uuidString)
        _ = UploadQueue(root: absentRoot, config: { (testConfig(), testCredentials()) },
                        transport: FakeTransport(), now: { clock.date() })
        XCTAssertFalse(FileManager.default.fileExists(atPath: absentRoot.path))
    }

    func testCompleteErrorInBodyRetriesThenSucceeds() async throws {
        let id = "20261204-237000-ef12"
        let part = Int(UploadQueue.partSize)
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: part + 1024)
        let fake = FakeTransport()
        var failedOnce = false
        fake.onComplete = { _ in
            if !failedOnce {
                failedOnce = true
                // HTTP 200 с <Error> в теле — повторяемая ошибка, не успех.
                throw S3Error(statusCode: 200, code: "InternalError",
                              message: "We encountered an internal error.", underlying: nil)
            }
            return "\"complete-etag\""
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let waiting = await waitUntil { self.state(queue, id)?.state == .waitingRetry }
        XCTAssertTrue(waiting)
        clock.advance(2.5)
        queue.wakeWorker()
        let ok = await waitUntil(timeout: 30) { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok, "статус: \(String(describing: self.state(queue, id)))")
        await queue.stop()
        XCTAssertEqual(fake.calls.filter { $0.op == "complete" }.count, 2)
        XCTAssertEqual(fake.calls.last?.op, "put")
        XCTAssertEqual(fake.calls.last?.key.hasSuffix("meta.json"), true)
    }

    // MARK: - одно назначение на запись

    func testDestinationChangeReuploadsWholeSet() async throws {
        let id = "20261205-100000-fx01"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        final class Box: @unchecked Sendable {
            var config = testConfig()
        }
        let box = Box()
        let fake = FakeTransport()
        var failedOnce = false
        fake.onPut = { key in
            if key.hasSuffix("system.m4a") && !failedOnce {
                failedOnce = true
                throw networkError()
            }
            return "\"etag\""
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock, config: { (box.config, testCredentials()) })
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        // mic ушёл в старый бакет, system упал — пауза.
        let waiting = await waitUntil {
            let p = AtomicJSON.read(RecordingProgress.self, from: dir.appendingPathComponent("upload.json"))
            return p?.files["mic.m4a"]?.state == .done && p?.state == .waitingRetry
        }
        XCTAssertTrue(waiting)
        XCTAssertEqual(fake.calls.filter { $0.op == "put" && $0.key.hasSuffix("mic.m4a") }.map(\.bucket), ["bucket"])

        // Смена бакета до uploaded_at → весь комплект заново в новое назначение.
        box.config = S3Config(endpoint: testConfig().endpoint, region: "us-east-1", bucket: "bucket-b")
        clock.advance(2.5)
        queue.wakeWorker()
        let ok = await waitUntil { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok, "статус: \(String(describing: self.state(queue, id)))")
        await queue.stop()

        let newBucketPuts = fake.calls.filter { $0.op == "put" && $0.bucket == "bucket-b" }
        XCTAssertEqual(newBucketPuts.map { String($0.key.split(separator: "/").last ?? "") },
                       ["mic.m4a", "system.m4a", "meta.json"], "meta.json последним в новом бакете")
        XCTAssertEqual(fake.calls.filter { $0.op == "put" && $0.key.hasSuffix("mic.m4a") }.count, 2)
        let progress = try XCTUnwrap(AtomicJSON.read(RecordingProgress.self,
                                                     from: dir.appendingPathComponent("upload.json")))
        XCTAssertEqual(progress.destination?.bucket, "bucket-b")
        XCTAssertNotNil(progress.uploadedAt)
    }

    func testDestinationChangeResetsMultipart() async throws {
        let id = "20261205-101000-fx02"
        let part = Int(UploadQueue.partSize)
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: part + 1024)
        final class Box: @unchecked Sendable {
            var config = testConfig()
        }
        let box = Box()
        let fake = FakeTransport()
        var failedOnce = false
        fake.onPart = { _, n in
            if n == 2 && !failedOnce {
                failedOnce = true
                throw networkError()
            }
            return "\"part-\(n)\""
        }
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock, config: { (box.config, testCredentials()) })
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let waiting = await waitUntil { self.state(queue, id)?.state == .waitingRetry }
        XCTAssertTrue(waiting)

        box.config = S3Config(endpoint: testConfig().endpoint, region: "us-east-1", bucket: "bucket-b")
        clock.advance(2.5)
        queue.wakeWorker()
        let ok = await waitUntil(timeout: 30) { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok, "статус: \(String(describing: self.state(queue, id)))")
        await queue.stop()

        // Старый uploadId не используется: новый create и обе части в новом бакете.
        XCTAssertEqual(fake.calls.filter { $0.op == "create" }.map(\.bucket), ["bucket", "bucket-b"])
        let part1 = fake.calls.filter { $0.op == "part" && $0.part == 1 }
        XCTAssertEqual(part1.map(\.bucket), ["bucket", "bucket-b"])
        XCTAssertTrue(fake.calls.filter { $0.op == "complete" }.allSatisfy { $0.bucket == "bucket-b" })
        let progress = try XCTUnwrap(AtomicJSON.read(RecordingProgress.self,
                                                     from: dir.appendingPathComponent("upload.json")))
        XCTAssertEqual(progress.destination?.bucket, "bucket-b")
    }

    func testSameDestinationNoReupload() async throws {
        let id = "20261205-102000-fx03"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        final class Box: @unchecked Sendable {
            var creds = testCredentials()
        }
        let box = Box()
        let fake = FakeTransport()
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock, config: { (testConfig(), box.creds) })
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let ok = await waitUntil { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok)
        let callsBefore = fake.calls.count

        // Смена только кредов (назначение то же) — повторной отправки нет.
        box.creds = S3Credentials(accessKeyId: "NEWKEY", secretAccessKey: "new-secret")
        queue.configChanged()
        queue.retryNow()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(fake.calls.count, callsBefore)
        XCTAssertEqual(state(queue, id)?.state, .done)
        await queue.stop()
    }

    func testDestinationChangeAfterDoneIgnored() async throws {
        let id = "20261205-103000-fx04"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        final class Box: @unchecked Sendable {
            var config = testConfig()
        }
        let box = Box()
        let fake = FakeTransport()
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock, config: { (box.config, testCredentials()) })
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let ok = await waitUntil { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok)
        let callsBefore = fake.calls.count

        // uploaded_at уже есть — смена бакета не переносит завершённую запись.
        box.config = S3Config(endpoint: testConfig().endpoint, region: "us-east-1", bucket: "bucket-b")
        queue.configChanged()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(fake.calls.count, callsBefore)
        XCTAssertEqual(state(queue, id)?.state, .done)
        let progress = try XCTUnwrap(AtomicJSON.read(RecordingProgress.self,
                                                     from: dir.appendingPathComponent("upload.json")))
        XCTAssertEqual(progress.destination?.bucket, "bucket")
        await queue.stop()
    }

    // MARK: - пустая очередь не просыпается периодически

    func testIdleQueueDoesNotWakePeriodically() async throws {
        let fake = FakeTransport()
        let clock = TestClock()
        let queue = makeQueue(fake: fake, clock: clock)
        queue.start()
        try await Task.sleep(nanoseconds: 300_000_000)
        let baseline = queue.decideCallCount()
        // 3 секунды простоя: ни одного таймерного пробуждения.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertEqual(queue.decideCallCount(), baseline, "пустая очередь не должна просыпаться по таймеру")
        XCTAssertTrue(fake.calls.isEmpty)

        // enqueue будит немедленно.
        let id = "20261205-104000-fx05"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        let ok = await waitUntil(timeout: 5) { self.state(queue, id)?.state == .done }
        XCTAssertTrue(ok, "enqueue должен разбудить воркер без таймера")
        await queue.stop()
    }
}
