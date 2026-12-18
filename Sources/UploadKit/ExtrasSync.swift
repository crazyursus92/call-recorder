import CryptoKit
import Foundation
import os

/// Отправка в S3 всего, что не звук: расшифровок, карточек людей и зашифрованной копии банка голосов.
/// Ключи только на запись (PutObject), поэтому из S3 ничего не удаляется: изменённый файл перезаписывается.
///
/// Ключи объектов:
/// - `<prefix>/YYYY/MM/DD/<recording_id>/transcript.json|transcript.md|title.json` — рядом со звуком;
/// - `<prefix>/people/<person_id>.md` — карточки людей;
/// - `<prefix>/people/voices.sqlite.enc` — банк голосов, AES-GCM (см. `BackupCrypto`).
public final class ExtrasSync: @unchecked Sendable {
    public struct Report: Equatable, Sendable {
        public var uploaded: [String] = []
        public var failed: [String] = []
        public var skippedVoices = false
    }

    public static let voicesKey = "people/voices.sqlite.enc"
    /// Признак записи, перенесённой из заметок: у неё нет звука, но расшифровку отправляем.
    public static let importMarker = "import.json"
    /// Файлы записи, кроме звука: расшифровка и название, заданное в Библиотеке.
    static let recordingFiles = ["transcript.json", "transcript.md", "title.json"]

    private let root: URL
    private let folders: @Sendable () -> [URL]
    private let config: @Sendable () -> (S3Config, S3Credentials)?
    private let backupKey: @Sendable () -> SymmetricKey?
    private let voices: @Sendable () -> Data?
    private let transport: S3Transport
    private let lock = NSLock()
    private var running = false
    private var again = false
    private var pending: DispatchWorkItem?
    private let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "ExtrasSync")

    public convenience init(root: URL, folders: @escaping @Sendable () -> [URL],
                            config: @escaping @Sendable () -> (S3Config, S3Credentials)?,
                            backupKey: @escaping @Sendable () -> SymmetricKey?,
                            voices: @escaping @Sendable () -> Data?) {
        self.init(root: root, folders: folders, config: config, backupKey: backupKey, voices: voices,
                  transport: URLSessionS3Client())
    }

    init(root: URL, folders: @escaping @Sendable () -> [URL],
         config: @escaping @Sendable () -> (S3Config, S3Credentials)?,
         backupKey: @escaping @Sendable () -> SymmetricKey?, voices: @escaping @Sendable () -> Data?,
         transport: S3Transport) {
        self.root = root
        self.folders = folders
        self.config = config
        self.backupKey = backupKey
        self.voices = voices
        self.transport = transport
    }

    /// Запустить проход через `delay` секунд. Пока проход ждёт запуска, новые вызовы к нему присоединяются.
    public func schedule(after delay: TimeInterval = 5) {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.locked { self.pending = nil }
            Task.detached(priority: .utility) { _ = await self.run() }
        }
        guard locked({ () -> Bool in
            guard pending == nil else { return false }
            pending = item
            return true
        }) else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Один проход. Если проход уже идёт, он повторится после окончания.
    @discardableResult
    public func run() async -> Report {
        guard locked({ () -> Bool in
            if running { again = true; return false }
            running = true
            return true
        }) else { return Report() }
        var total = Report()
        while true {
            let report = await pass()
            total.uploaded += report.uploaded
            total.failed += report.failed
            total.skippedVoices = total.skippedVoices || report.skippedVoices
            let repeatPass = locked { () -> Bool in
                if again { again = false; return true }
                running = false
                return false
            }
            if !repeatPass { return total }
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Проход

    private struct UploadedMark: Decodable {
        var uploadedAt: Date?
        enum CodingKeys: String, CodingKey { case uploadedAt = "uploaded_at" }
    }

    private struct State: Codable { var sent: [String: String] = [:] }
    private var stateURL: URL { root.appendingPathComponent("extras-sync.json") }

    private func pass() async -> Report {
        var report = Report()
        guard let (config, credentials) = config() else { return report }
        let prefix = config.prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var state = AtomicJSON.read(State.self, from: stateURL) ?? State()

        func send(_ body: Data, key: String, type: String, fingerprint: String) async {
            guard state.sent[key] != fingerprint else { return }
            do {
                _ = try await transport.putObject(key: "\(prefix)/\(key)", body: body, contentType: type,
                                                  config: config, credentials: credentials)
                state.sent[key] = fingerprint
                report.uploaded.append(key)
                try? AtomicJSON.write(state, to: stateURL)
            } catch {
                report.failed.append(key)
                log.error("extras: \(key, privacy: .public) не отправлен: \(String(describing: error), privacy: .public)")
            }
        }

        for (id, directory) in recordings() {
            guard let path = Self.datePath(id) else { continue }
            for name in Self.recordingFiles {
                guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { continue }
                await send(data, key: "\(path)/\(id)/\(name)",
                           type: name.hasSuffix(".json") ? "application/json" : "text/markdown; charset=utf-8",
                           fingerprint: Self.hash(data))
            }
        }

        let people = root.appendingPathComponent("people", isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: people.path)) ?? []).sorted()
        for name in names where name.hasSuffix(".md") && !name.hasPrefix(".") {
            guard let data = try? Data(contentsOf: people.appendingPathComponent(name)) else { continue }
            await send(data, key: "people/\(name)", type: "text/markdown; charset=utf-8", fingerprint: Self.hash(data))
        }

        if let plain = voices() {
            if let key = backupKey(), let sealed = try? BackupCrypto.seal(plain, key: key) {
                await send(sealed, key: Self.voicesKey, type: "application/octet-stream",
                           fingerprint: Self.hash(plain) + "-" + BackupCrypto.fingerprint(key))
            } else {
                report.skippedVoices = true
            }
        }
        return report
    }

    /// Записи, чьи расшифровки уходят в S3: звук уже отправлен (upload.json с uploaded_at) или запись перенесена.
    func recordings() -> [(String, URL)] {
        var seen = Set<String>()
        var result: [(String, URL)] = []
        for folder in folders() {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
            for name in names where !name.hasPrefix(".") && !seen.contains(name) {
                let directory = folder.appendingPathComponent(name, isDirectory: true)
                let imported = FileManager.default.fileExists(atPath: directory.appendingPathComponent(Self.importMarker).path)
                let uploaded = AtomicJSON.read(UploadedMark.self, from: directory.appendingPathComponent("upload.json"))?
                    .uploadedAt != nil
                guard imported || uploaded else { continue }
                seen.insert(name)
                result.append((name, directory))
            }
        }
        return result
    }

    /// `20261216-132942-91a2` → `2026/12/16`, как у звука в UploadQueue.
    static func datePath(_ id: String) -> String? {
        let digits = Array(id.prefix(8))
        guard digits.count == 8, digits.allSatisfy(\.isNumber) else { return nil }
        return "\(String(digits[0..<4]))/\(String(digits[4..<6]))/\(String(digits[6..<8]))"
    }

    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
