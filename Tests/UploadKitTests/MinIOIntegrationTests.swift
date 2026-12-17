import Darwin
import Foundation
import XCTest
@testable import UploadKit

// Интеграционные тесты на MinIO в Docker. Включаются UPLOADKIT_MINIO=1,
// обычный swift test их пропускает. Контейнер удаляется в teardown.

func dockerBinary() -> String {
    for c in ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/usr/bin/docker"]
    where FileManager.default.fileExists(atPath: c) { return c }
    return "/usr/local/bin/docker"
}

@discardableResult
func runDocker(_ args: [String]) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: dockerBinary())
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let out = String(data: data, encoding: .utf8) ?? ""
    guard p.terminationStatus == 0 else {
        throw NSError(domain: "MinIOFixture", code: Int(p.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "docker \(args.joined(separator: " ")): \(out)"])
    }
    return out
}

func freePort() throws -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw NSError(domain: "MinIOFixture", code: 1) }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let bound = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
    guard bound else { throw NSError(domain: "MinIOFixture", code: 2) }
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            getsockname(fd, sa, &len) == 0
        }
    }
    guard named else { throw NSError(domain: "MinIOFixture", code: 3) }
    return UInt16(bigEndian: addr.sin_port)
}

final class MinIOFixture: @unchecked Sendable {
    let port: UInt16
    let name: String
    let bucket = "calls-test"
    let accessKey = "minioadmin"
    let secretKey = "minioadmin"

    init(port: UInt16, name: String) {
        self.port = port
        self.name = name
    }

    var endpoint: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var config: S3Config { S3Config(endpoint: endpoint, region: "us-east-1", bucket: bucket, pathStyle: true) }
    var credentials: S3Credentials { S3Credentials(accessKeyId: accessKey, secretAccessKey: secretKey) }

    static func start() async throws -> MinIOFixture {
        let fx = MinIOFixture(port: try freePort(),
                              name: "uploadkit-minio-" + UUID().uuidString.prefix(8))
        try runDocker(["run", "-d", "--name", fx.name,
                       "-p", "127.0.0.1:\(fx.port):9000",
                       "-e", "MINIO_ROOT_USER=\(fx.accessKey)",
                       "-e", "MINIO_ROOT_PASSWORD=\(fx.secretKey)",
                       "minio/minio", "server", "/data"])
        do {
            try await fx.waitHealthy(timeout: 60)
            try await fx.createBucket()
        } catch {
            fx.remove()
            throw error
        }
        return fx
    }

    func stopContainer() throws { try runDocker(["stop", "-t", "1", name]) }
    func startContainer() throws { try runDocker(["start", name]) }
    func remove() { try? runDocker(["rm", "-f", name]) }

    func waitHealthy(timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        // cluster, а не live: live отвечает 200 до готовности S3-слоя.
        let url = endpoint.appendingPathComponent("minio/health/cluster")
        while Date() < deadline {
            if let (_, resp) = try? await URLSession.shared.data(from: url),
               (resp as? HTTPURLResponse)?.statusCode == 200 { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw NSError(domain: "MinIOFixture", code: 4,
                      userInfo: [NSLocalizedDescriptionKey: "MinIO не поднялся за \(timeout) с"])
    }

    // Проверочные запросы тестовым ключом с любыми правами (не боевой код).
    func signedRequest(method: String, path: String, query: [URLQueryItem]? = nil, body: Data = Data()) -> URLRequest {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(port)
        comps.percentEncodedPath = path
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { SigV4.uriEncode(String($0)) }
            .joined(separator: "/")
        comps.queryItems = query
        let url = comps.url!
        let signed = SigV4.signedHeaders(method: method, url: url, headers: [:],
                                         payloadHash: SigV4.sha256Hex(body),
                                         credentials: credentials, region: "us-east-1", date: Date())
        var r = URLRequest(url: url)
        r.httpMethod = method
        for (k, v) in signed { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    func createBucket() async throws {
        try await createBucket(named: bucket)
    }

    func createBucket(named name: String) async throws {
        // Сразу после старта MinIO может ответить 503 на S3-запрос — повторяем.
        let deadline = Date().addingTimeInterval(30)
        var lastStatus = -1
        while Date() < deadline {
            let req = signedRequest(method: "PUT", path: "/\(name)")
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse {
                lastStatus = http.statusCode
                if (200..<300).contains(http.statusCode) { return }
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw NSError(domain: "MinIOFixture", code: 5,
                      userInfo: [NSLocalizedDescriptionKey: "не удалось создать бакет \(name) (HTTP \(lastStatus))"])
    }

    func objectData(key: String, bucket: String? = nil) async throws -> Data {
        let req = signedRequest(method: "GET", path: "/\(bucket ?? self.bucket)/\(key)")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "MinIOFixture", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "GET \(key): \((resp as? HTTPURLResponse)?.statusCode ?? -1)"])
        }
        return data
    }

    func lastModified(key: String, bucket: String? = nil) async throws -> Date {
        let req = signedRequest(method: "HEAD", path: "/\(bucket ?? self.bucket)/\(key)")
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let header = http.value(forHTTPHeaderField: "Last-Modified") else {
            throw NSError(domain: "MinIOFixture", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "HEAD \(key) не дал Last-Modified"])
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = f.date(from: header) else {
            throw NSError(domain: "MinIOFixture", code: 8)
        }
        return date
    }
}

/// Считает реальные вызовы к S3; опциональная пауза после завершения объекта —
/// чтобы серверные LastModified (секундная точность) гарантированно различались.
final class CountingTransport: S3Transport, @unchecked Sendable {
    struct Call {
        let op: String
        let key: String
        let part: Int
        let bucket: String
        let at: Date
    }

    private let inner: S3Transport
    private let pauseAfterObject: TimeInterval
    private let lock = NSLock()
    private var _calls: [Call] = []

    /// Хук после успешного PutObject (для смены назначения ровно между файлами).
    var afterPut: ((String) async -> Void)?

    init(inner: S3Transport = URLSessionS3Client(), pauseAfterObject: TimeInterval = 0) {
        self.inner = inner
        self.pauseAfterObject = pauseAfterObject
    }

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    private func record(_ op: String, _ key: String, _ part: Int, bucket: String) {
        lock.lock()
        _calls.append(Call(op: op, key: key, part: part, bucket: bucket, at: Date()))
        lock.unlock()
    }

    private func pause() async {
        if pauseAfterObject > 0 {
            try? await Task.sleep(nanoseconds: UInt64(pauseAfterObject * 1_000_000_000))
        }
    }

    func putObject(key: String, body: Data, contentType: String?,
                   config: S3Config, credentials: S3Credentials) async throws -> String {
        let etag = try await inner.putObject(key: key, body: body, contentType: contentType,
                                             config: config, credentials: credentials)
        record("put", key, 0, bucket: config.bucket)
        await afterPut?(key)
        await pause()
        return etag
    }

    func createMultipartUpload(key: String, contentType: String?,
                               config: S3Config, credentials: S3Credentials) async throws -> String {
        let id = try await inner.createMultipartUpload(key: key, contentType: contentType,
                                                       config: config, credentials: credentials)
        record("create", key, 0, bucket: config.bucket)
        return id
    }

    func uploadPart(key: String, uploadId: String, partNumber: Int, body: Data,
                    config: S3Config, credentials: S3Credentials) async throws -> String {
        let etag = try await inner.uploadPart(key: key, uploadId: uploadId, partNumber: partNumber,
                                              body: body, config: config, credentials: credentials)
        record("part", key, partNumber, bucket: config.bucket)
        return etag
    }

    func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart],
                                 config: S3Config, credentials: S3Credentials) async throws -> String {
        let etag = try await inner.completeMultipartUpload(key: key, uploadId: uploadId, parts: parts,
                                                           config: config, credentials: credentials)
        record("complete", key, 0, bucket: config.bucket)
        await pause()
        return etag
    }
}

func rssKB() -> Int {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-o", "rss=", "-p", String(ProcessInfo.processInfo.processIdentifier)]
    let pipe = Pipe()
    p.standardOutput = pipe
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return Int((String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
}

final class MinIOIntegrationTests: XCTestCase {
    var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("uploadkit-minio-" + UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func skipUnlessEnabled() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["UPLOADKIT_MINIO"] != "1",
                      "MinIO-тест выключен: задайте UPLOADKIT_MINIO=1")
    }

    private func makeQueue(root: URL, fixture: MinIOFixture, transport: S3Transport) -> UploadQueue {
        let cfg = fixture.config
        let creds = fixture.credentials
        return UploadQueue(root: root, config: { (cfg, creds) }, transport: transport, now: { Date() })
    }

    func testEndToEndOrderKeysAndContent() async throws {
        try skipUnlessEnabled()
        let fx = try await MinIOFixture.start()
        addTeardownBlock { fx.remove() }

        let id = "20261204-120000-min1"
        let mib = 1 << 20
        let dir = try makeRecording(root: root, id: id, micSize: 1 * mib, systemSize: 20 * mib)
        let transport = CountingTransport(pauseAfterObject: 1.1)
        let queue = makeQueue(root: root, fixture: fx, transport: transport)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let ok = await waitUntil(timeout: 180) {
            queue.statuses().first?.state == .done
        }
        XCTAssertTrue(ok, "статус: \(queue.statuses())")
        await queue.stop()

        let keys = ["mic.m4a", "system.m4a", "meta.json"].map { "calls/2026/12/04/\(id)/\($0)" }
        // Содержимое совпадает с локальным.
        for (i, name) in ["mic.m4a", "system.m4a", "meta.json"].enumerated() {
            let local = try Data(contentsOf: dir.appendingPathComponent(name))
            let remote = try await fx.objectData(key: keys[i])
            XCTAssertEqual(SigV4.sha256Hex(remote), SigV4.sha256Hex(local), "содержимое \(name) разошлось")
        }
        // meta.json появился последним по серверному времени.
        let times = try await [fx.lastModified(key: keys[0]), fx.lastModified(key: keys[1]), fx.lastModified(key: keys[2])]
        XCTAssertLessThan(times[0], times[1])
        XCTAssertLessThan(times[1], times[2])
        // Клиентский порядок вызовов: mic → multipart system → meta.
        let ops = transport.calls.map { "\($0.op):\($0.key.split(separator: "/").last ?? "")" }
        XCTAssertEqual(ops.first, "put:mic.m4a")
        XCTAssertEqual(ops.last, "put:meta.json")
        XCTAssertEqual(ops.filter { $0.hasPrefix("part:") }.count, 3)
        // uploaded_at записан.
        let progress = try XCTUnwrap(AtomicJSON.read(RecordingProgress.self,
                                                     from: dir.appendingPathComponent("upload.json")))
        XCTAssertNotNil(progress.uploadedAt)
    }

    func testMultipartResumeAfterCrash() async throws {
        try skipUnlessEnabled()
        let fx = try await MinIOFixture.start()
        addTeardownBlock { fx.remove() }

        let id = "20261204-130000-min2"
        let mib = 1 << 20
        let dir = try makeRecording(root: root, id: id, micSize: 1 * mib, systemSize: 20 * mib)
        let transport = CountingTransport()
        let queue = makeQueue(root: root, fixture: fx, transport: transport)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()

        // «Падение» после первой подтверждённой части.
        let firstPart = await waitUntil(timeout: 120) {
            let p = AtomicJSON.read(RecordingProgress.self, from: dir.appendingPathComponent("upload.json"))
            return (p?.files["system.m4a"]?.parts.count ?? 0) >= 1
        }
        XCTAssertTrue(firstPart)
        await queue.stop()

        // Новый процесс на тот же root.
        let queue2 = makeQueue(root: root, fixture: fx, transport: transport)
        queue2.start()
        let ok = await waitUntil(timeout: 180) { queue2.statuses().first?.state == .done }
        XCTAssertTrue(ok, "статус: \(queue2.statuses())")
        await queue2.stop()

        let systemKey = "calls/2026/12/04/\(id)/system.m4a"
        let part1 = transport.calls.filter { $0.op == "part" && $0.key == systemKey && $0.part == 1 }
        XCTAssertEqual(part1.count, 1, "готовая часть 1 не должна отправляться повторно")
        XCTAssertEqual(transport.calls.filter { $0.op == "complete" && $0.key == systemKey }.count, 1)
        let local = try Data(contentsOf: dir.appendingPathComponent("system.m4a"))
        let remote = try await fx.objectData(key: systemKey)
        XCTAssertEqual(SigV4.sha256Hex(remote), SigV4.sha256Hex(local))
    }

    func testSpeakersBeforeMetaEndToEnd() async throws {
        try skipUnlessEnabled()
        let fx = try await MinIOFixture.start(); addTeardownBlock { fx.remove() }
        let id = "20261208-120000-spkr"
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 16)
        let speakers = Data("{\"schema\":1,\"app\":\"us.zoom.xos\",\"samples\":[]}".utf8)
        try speakers.write(to: dir.appendingPathComponent("speakers.json"))
        let transport = CountingTransport(pauseAfterObject: 1.1)
        let queue = makeQueue(root: root, fixture: fx, transport: transport)
        queue.enqueue(recordingDirectory: dir, recordingId: id); queue.start()
        let done = await waitUntil(timeout: 60) { queue.statuses().first?.state == .done }; XCTAssertTrue(done)
        await queue.stop()
        let names = ["mic.m4a", "system.m4a", "speakers.json", "meta.json"]
        XCTAssertEqual(transport.calls.filter { $0.op == "put" }.map { String($0.key.split(separator: "/").last!) }, names)
        let prefix = "calls/2026/12/08/\(id)/"
        let remote = try await fx.objectData(key: prefix + "speakers.json"); XCTAssertEqual(remote, speakers)
        let speakerTime = try await fx.lastModified(key: prefix + "speakers.json")
        let metaTime = try await fx.lastModified(key: prefix + "meta.json")
        XCTAssertLessThan(speakerTime, metaTime)
    }

    func testNetworkOutageRecovery() async throws {
        try skipUnlessEnabled()
        let fx = try await MinIOFixture.start()
        addTeardownBlock { fx.remove() }

        let id = "20261204-140000-min3"
        let mib = 1 << 20
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 20 * mib)
        let transport = CountingTransport()
        let queue = makeQueue(root: root, fixture: fx, transport: transport)
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()

        let uploading = await waitUntil(timeout: 120) {
            (queue.statuses().first?.bytesSent ?? 0) >= UploadQueue.partSize
        }
        XCTAssertTrue(uploading)
        // Обрыв: контейнер остановлен. NWPathMonitor видит сеть хоста (она жива),
        // поэтому восстановление идёт через backoff — это проверяем.
        try fx.stopContainer()
        let waiting = await waitUntil(timeout: 120) {
            queue.statuses().first?.state == .waitingRetry
        }
        XCTAssertTrue(waiting, "статус: \(queue.statuses())")
        try fx.startContainer()
        try await fx.waitHealthy(timeout: 60)

        let ok = await waitUntil(timeout: 240) { queue.statuses().first?.state == .done }
        XCTAssertTrue(ok, "статус: \(queue.statuses())")
        await queue.stop()
        let key = "calls/2026/12/04/\(id)/system.m4a"
        let local = try Data(contentsOf: dir.appendingPathComponent("system.m4a"))
        let remote = try await fx.objectData(key: key)
        XCTAssertEqual(SigV4.sha256Hex(remote), SigV4.sha256Hex(local))
    }

    func testNonAsciiPrefixUpload() async throws {
        try skipUnlessEnabled()
        let fx = try await MinIOFixture.start()
        addTeardownBlock { fx.remove() }

        let id = "20261204-160000-min5"
        let dir = try makeRecording(root: root, id: id, micSize: 4096, systemSize: 4096)
        // Нелатинский префикс: кодирование UTF-8 и подпись должны быть корректны на живом сервере.
        let cfg = S3Config(endpoint: fx.endpoint, region: "us-east-1", bucket: fx.bucket,
                           prefix: "звонки", pathStyle: true)
        let creds = fx.credentials
        let queue = UploadQueue(root: root, config: { (cfg, creds) },
                                transport: URLSessionS3Client(), now: { Date() })
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let ok = await waitUntil(timeout: 120) { queue.statuses().first?.state == .done }
        XCTAssertTrue(ok, "статус: \(queue.statuses())")
        await queue.stop()

        for name in ["mic.m4a", "system.m4a", "meta.json"] {
            let key = "звонки/2026/12/04/\(id)/\(name)"
            let local = try Data(contentsOf: dir.appendingPathComponent(name))
            let remote = try await fx.objectData(key: key)
            XCTAssertEqual(SigV4.sha256Hex(remote), SigV4.sha256Hex(local), "содержимое \(name) разошлось")
        }
    }

    /// На живом MinIO: смена бакета после mic → весь комплект в новом бакете, meta последним.
    func testDestinationChangeMidUpload() async throws {
        try skipUnlessEnabled()
        let fx = try await MinIOFixture.start()
        addTeardownBlock { fx.remove() }
        try await fx.createBucket(named: "calls-test-b")

        let id = "20261204-170000-min6"
        let mib = 1 << 20
        let dir = try makeRecording(root: root, id: id, micSize: 1 * mib, systemSize: 20 * mib)
        final class Box: @unchecked Sendable {
            var config: S3Config
            init(_ c: S3Config) { config = c }
        }
        let box = Box(fx.config)
        let creds = fx.credentials
        let transport = CountingTransport(pauseAfterObject: 1.1)
        let queue = UploadQueue(root: root, config: { (box.config, creds) },
                                transport: transport, now: { Date() })
        // Смена назначения ровно после завершения mic в старом бакете.
        transport.afterPut = { key in
            if key.hasSuffix("mic.m4a") && box.config.bucket == fx.bucket {
                box.config = S3Config(endpoint: fx.endpoint, region: "us-east-1",
                                      bucket: "calls-test-b", pathStyle: true)
                queue.configChanged()
            }
        }
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()
        let ok = await waitUntil(timeout: 180) { queue.statuses().first?.state == .done }
        XCTAssertTrue(ok, "статус: \(queue.statuses())")
        await queue.stop()

        // Все три объекта в новом бакете, содержимое совпадает.
        for name in ["mic.m4a", "system.m4a", "meta.json"] {
            let key = "calls/2026/12/04/\(id)/\(name)"
            let local = try Data(contentsOf: dir.appendingPathComponent(name))
            let remote = try await fx.objectData(key: key, bucket: "calls-test-b")
            XCTAssertEqual(SigV4.sha256Hex(remote), SigV4.sha256Hex(local), "содержимое \(name) разошлось")
        }
        // meta.json последним по серверному времени в новом бакете.
        let keys = ["mic.m4a", "system.m4a", "meta.json"].map { "calls/2026/12/04/\(id)/\($0)" }
        let times = try await [fx.lastModified(key: keys[0], bucket: "calls-test-b"),
                               fx.lastModified(key: keys[1], bucket: "calls-test-b"),
                               fx.lastModified(key: keys[2], bucket: "calls-test-b")]
        XCTAssertLessThan(times[0], times[1])
        XCTAssertLessThan(times[1], times[2])
        // mic отправлялся дважды: в старый бакет и заново в новый; весь второй комплект — в новый.
        let micPuts = transport.calls.filter { $0.op == "put" && $0.key.hasSuffix("mic.m4a") }
        XCTAssertEqual(micPuts.map(\.bucket), [fx.bucket, "calls-test-b"])
        XCTAssertEqual(transport.calls.filter { $0.bucket == "calls-test-b" }.last?.key.hasSuffix("meta.json"), true)
        let progress = try XCTUnwrap(AtomicJSON.read(RecordingProgress.self,
                                                     from: dir.appendingPathComponent("upload.json")))
        XCTAssertEqual(progress.destination?.bucket, "calls-test-b")
        XCTAssertNotNil(progress.uploadedAt)
    }

    func testLargeFileRSSDoesNotGrowWithSize() async throws {
        try skipUnlessEnabled()
        let fx = try await MinIOFixture.start()
        addTeardownBlock { fx.remove() }

        let id = "20261204-150000-min4"
        let mib = 1 << 20
        let dir = try makeRecording(root: root, id: id, micSize: 16, systemSize: 200 * mib)
        let baseline = rssKB()
        let queue = makeQueue(root: root, fixture: fx, transport: URLSessionS3Client())
        queue.enqueue(recordingDirectory: dir, recordingId: id)
        queue.start()

        var peak = baseline
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            if queue.statuses().first?.state == .done { break }
            peak = max(peak, rssKB())
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(queue.statuses().first?.state, .done, "статус: \(queue.statuses())")
        await queue.stop()
        let after = rssKB()
        print("RSS 200MiB upload: baseline=\(baseline)KB peak=\(peak)KB after=\(after)KB growth=\(peak - baseline)KB")
        // При чтении целиком рост был бы ~200 МиБ; порция 8 МиБ даёт десятки МиБ максимум.
        XCTAssertLessThan(peak - baseline, 100 * 1024, "память растёт с размером файла")
    }
}
