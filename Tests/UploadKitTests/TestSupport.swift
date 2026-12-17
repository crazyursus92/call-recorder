import Foundation
@testable import UploadKit

/// Управляемые часы для детерминированных тестов backoff.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(start: Date = Date(timeIntervalSince1970: 1_764_800_000)) { value = start }

    func date() -> Date {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); value = value.addingTimeInterval(seconds); lock.unlock()
    }
}

/// Фейковый транспорт: пишет вызовы, поведение задаётся хуками.
final class FakeTransport: S3Transport, @unchecked Sendable {
    struct Call: Equatable {
        let op: String
        let key: String
        let part: Int
        let bytes: Int
        let bucket: String
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var uploadSeq = 0

    var onPut: ((String) throws -> String)?
    var onCreate: ((String) throws -> String)?
    var onPart: ((String, Int) throws -> String)?
    var onComplete: ((String) throws -> String)?

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    private func record(_ op: String, _ key: String, _ part: Int = 0, _ bytes: Int = 0, bucket: String) {
        lock.lock()
        _calls.append(Call(op: op, key: key, part: part, bytes: bytes, bucket: bucket))
        lock.unlock()
    }

    func putObject(key: String, body: Data, contentType: String?,
                   config: S3Config, credentials: S3Credentials) async throws -> String {
        record("put", key, 0, body.count, bucket: config.bucket)
        if let onPut { return try onPut(key) }
        return "\"put-etag\""
    }

    func createMultipartUpload(key: String, contentType: String?,
                               config: S3Config, credentials: S3Credentials) async throws -> String {
        record("create", key, bucket: config.bucket)
        if let onCreate { return try onCreate(key) }
        lock.lock(); uploadSeq += 1; let seq = uploadSeq; lock.unlock()
        return "upload-\(seq)"
    }

    func uploadPart(key: String, uploadId: String, partNumber: Int, body: Data,
                    config: S3Config, credentials: S3Credentials) async throws -> String {
        record("part", key, partNumber, body.count, bucket: config.bucket)
        if let onPart { return try onPart(key, partNumber) }
        return "\"part-\(partNumber)\""
    }

    func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart],
                                 config: S3Config, credentials: S3Credentials) async throws -> String {
        record("complete", key, bucket: config.bucket)
        if let onComplete { return try onComplete(key) }
        return "\"complete-etag\""
    }
}

func testConfig() -> S3Config {
    S3Config(endpoint: URL(string: "https://s3.example.com")!, region: "us-east-1", bucket: "bucket")
}

func testCredentials() -> S3Credentials {
    S3Credentials(accessKeyId: "TESTKEY", secretAccessKey: "test-secret")
}

func networkError() -> S3Error {
    S3Error(statusCode: nil, code: nil, message: nil, underlying: "тестовый обрыв сети")
}

/// Создаёт каталог записи с файлами заданных размеров (пишет порциями, без больших аллокаций).
func makeRecording(root: URL, id: String, micSize: Int, systemSize: Int) throws -> URL {
    let dir = root.appendingPathComponent("recordings").appendingPathComponent(id)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try writeTestFile(url: dir.appendingPathComponent("mic.m4a"), size: micSize)
    try writeTestFile(url: dir.appendingPathComponent("system.m4a"), size: systemSize)
    let meta = """
    {"schema":1,"recording_id":"\(id)","tracks":{"mic":{"file":"mic.m4a","role":"owner"},"system":{"file":"system.m4a","role":"others"}}}
    """
    try Data(meta.utf8).write(to: dir.appendingPathComponent("meta.json"))
    return dir
}

func writeTestFile(url: URL, size: Int) throws {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    let chunk = Data(repeating: 0x41, count: min(size, 1 << 20))
    var remaining = size
    while remaining > 0 {
        let n = min(remaining, chunk.count)
        try handle.write(contentsOf: chunk.prefix(n))
        remaining -= n
    }
}

/// Ждёт выполнения условия (воркер очереди просыпается раз в секунду).
func waitUntil(timeout: TimeInterval = 15, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return condition()
}
