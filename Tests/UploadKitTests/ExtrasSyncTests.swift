import CryptoKit
import Foundation
import XCTest
@testable import UploadKit

final class ExtrasSyncTests: XCTestCase {
    final class Recorder: S3Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: Data] = [:]
        var failing: Set<String> = []
        var bodies: [String: Data] { lock.lock(); defer { lock.unlock() }; return stored }
        func putObject(key: String, body: Data, contentType: String?, config: S3Config, credentials: S3Credentials) async throws -> String {
            if failing.contains(key) { throw S3Error(statusCode: 500, code: "InternalError", message: nil, underlying: nil) }
            lock.lock(); stored[key] = body; lock.unlock()
            return "etag"
        }
        func createMultipartUpload(key: String, contentType: String?, config: S3Config, credentials: S3Credentials) async throws -> String { fatalError() }
        func uploadPart(key: String, uploadId: String, partNumber: Int, body: Data, config: S3Config, credentials: S3Credentials) async throws -> String { fatalError() }
        func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart], config: S3Config, credentials: S3Credentials) async throws -> String { fatalError() }
    }

    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("extras-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testCryptoRoundTripAndKeyText() throws {
        let key = SymmetricKey(size: .bits256)
        let sealed = try BackupCrypto.seal(Data("голоса".utf8), key: key)
        XCTAssertEqual(sealed.prefix(5), Data("CRVB1".utf8))
        XCTAssertEqual(String(decoding: try BackupCrypto.open(sealed, key: key), as: UTF8.self), "голоса")
        XCTAssertThrowsError(try BackupCrypto.open(sealed, key: SymmetricKey(size: .bits256))) {
            XCTAssertEqual($0 as? BackupKeyError, .wrongKey)
        }
        var tampered = sealed; tampered[tampered.count - 1] ^= 1
        XCTAssertThrowsError(try BackupCrypto.open(tampered, key: key))
        XCTAssertThrowsError(try BackupCrypto.open(Data("plain sqlite".utf8), key: key)) {
            XCTAssertEqual($0 as? BackupKeyError, .notABackup)
        }
        let text = BackupCrypto.text(of: key)
        XCTAssertTrue(text.hasPrefix("crvb1-"))
        let back = try BackupCrypto.key(fromText: "  \(text)\n")
        XCTAssertEqual(back.withUnsafeBytes { Data($0) }, key.withUnsafeBytes { Data($0) })
        XCTAssertThrowsError(try BackupCrypto.key(fromText: "crvb1-AAAA"))
    }

    func testUploadsTranscriptsPeopleAndEncryptedVoicesOnce() async throws {
        let root = try home()
        let recordings = root.appendingPathComponent("recordings")
        let uploaded = recordings.appendingPathComponent("20261210-110002-ab12")
        let local = recordings.appendingPathComponent("20261211-120000-cd34")
        let imported = recordings.appendingPathComponent("20261212-090000-ef56")
        for dir in [uploaded, local, imported] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("{\"t\":1}".utf8).write(to: dir.appendingPathComponent("transcript.json"))
            try Data("# Расшифровка\n".utf8).write(to: dir.appendingPathComponent("transcript.md"))
        }
        try Data(#"{"recording_id":"20261210-110002-ab12","uploaded_at":"2026-12-10T12:00:00Z"}"#.utf8)
            .write(to: uploaded.appendingPathComponent("upload.json"))
        try Data("{}".utf8).write(to: imported.appendingPathComponent("import.json"))
        let people = root.appendingPathComponent("people")
        try FileManager.default.createDirectory(at: people, withIntermediateDirectories: true)
        try Data("# Олег\n".utf8).write(to: people.appendingPathComponent("p1.md"))
        try Data("{}".utf8).write(to: people.appendingPathComponent("imported-meetings.json"))

        let transport = Recorder()
        let key = SymmetricKey(size: .bits256)
        let voices = Box<Data?>(Data("SQLite format 3".utf8))
        let enabled = Box(true)
        var config = testConfig(); config.prefix = "/calls/"
        let sync = ExtrasSync(root: root, folders: { [recordings] },
                              config: { enabled.value ? (config, testCredentials()) : nil },
                              backupKey: { key }, voices: { voices.value }, transport: transport)

        let report = await sync.run()
        XCTAssertEqual(Set(report.uploaded), [
            "2026/12/10/20261210-110002-ab12/transcript.json", "2026/12/10/20261210-110002-ab12/transcript.md",
            "2026/12/12/20261212-090000-ef56/transcript.json", "2026/12/12/20261212-090000-ef56/transcript.md",
            "people/p1.md", "people/voices.sqlite.enc",
        ], "Запись, чей звук ещё не выгружен, ждёт; служебный JSON людей не уходит")
        XCTAssertTrue(transport.bodies.keys.allSatisfy { $0.hasPrefix("calls/") })
        let sealed = try XCTUnwrap(transport.bodies["calls/people/voices.sqlite.enc"])
        XCTAssertNil(sealed.range(of: Data("SQLite".utf8)), "В S3 уходит только шифротекст")
        XCTAssertEqual(try BackupCrypto.open(sealed, key: key), Data("SQLite format 3".utf8))

        let second = await sync.run()
        XCTAssertEqual(second.uploaded, [], "Без изменений повторно ничего не отправляется")
        try Data("{\"t\":2}".utf8).write(to: uploaded.appendingPathComponent("transcript.json"))
        voices.value = Data("SQLite format 3 v2".utf8)
        let third = await sync.run()
        XCTAssertEqual(Set(third.uploaded),
                       ["2026/12/10/20261210-110002-ab12/transcript.json", "people/voices.sqlite.enc"])

        try Data(#"{"schema":1,"title":"Планёрка"}"#.utf8).write(to: imported.appendingPathComponent("title.json"))
        try Data(#"{"schema":1,"title":"Ещё не выгружено"}"#.utf8).write(to: local.appendingPathComponent("title.json"))
        let renamed = await sync.run()
        XCTAssertEqual(renamed.uploaded, ["2026/12/12/20261212-090000-ef56/title.json"],
                       "Новое название уходит в S3 рядом с расшифровкой; запись без выгруженного звука ждёт")

        transport.failing = ["calls/people/p1.md"]
        try Data("# Олег Минин\n".utf8).write(to: people.appendingPathComponent("p1.md"))
        let failed = await sync.run()
        XCTAssertEqual(failed.failed, ["people/p1.md"])
        transport.failing = []
        let retried = await sync.run()
        XCTAssertEqual(retried.uploaded, ["people/p1.md"], "Неудача повторяется в следующий раз")

        enabled.value = false
        try Data("# Олег Минин 2\n".utf8).write(to: people.appendingPathComponent("p1.md"))
        let off = await sync.run()
        XCTAssertEqual(off, ExtrasSync.Report(), "Выгрузка выключена — ничего не уходит")
    }

    func testVoicesWithoutKeyAreNotSentInPlain() async throws {
        let root = try home()
        let transport = Recorder()
        let sync = ExtrasSync(root: root, folders: { [] }, config: { (testConfig(), testCredentials()) },
                              backupKey: { nil }, voices: { Data("SQLite".utf8) }, transport: transport)
        let report = await sync.run()
        XCTAssertTrue(report.skippedVoices)
        XCTAssertTrue(transport.bodies.isEmpty)
    }
}
