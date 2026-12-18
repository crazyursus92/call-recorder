import CryptoKit
import XCTest
@testable import ModelInstallKit
@testable import ProcessKit

func writeTestModel(_ model: ModelVersion, at location: URL) throws {
    let fm = FileManager.default
    var sizes: [String: Int64] = [:]
    for source in ModelPackages.sources(model) {
        for path in source.paths {
            let relative = source.target + "/" + path
            let url = location.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
            sizes[relative] = 1
        }
    }
    if model.id == .diarizer {
        try Data(model.revision.utf8).write(to: location.appendingPathComponent(ModelPackages.fluidFolder + "/.fluidaudio-revision"))
    }
    try ProcessingJSON.write(ModelDisk.Inventory(revision: model.revision, files: sizes),
        to: location.appendingPathComponent("inventory.json"))
}

final class ModelStoreTests: XCTestCase {
    private let sha = String(repeating: "a", count: 40)
    private var revision: String { sha + "-" + ModelPackages.tokenizerSHA }
    private let report = RunControl(check: {}, progress: { _ in })

    private final class Remote: ModelRemote {
        let root: URL
        let sha: String
        var folders: [String] = []
        var requests: [String] = []
        var downloads = 0
        var changed: Set<String> = []
        var incomplete: Set<String> = []
        var incompatible: Set<String> = []
        var corrupt = false

        init(root: URL, sha: String) {
            self.root = root
            self.sha = sha
        }

        func latestWhisper() async throws -> String { sha }

        func tree(repo: String, sha: String, directory: String, recursive: Bool) async throws -> [ModelTreeEntry] {
            requests.append(directory)
            if !recursive {
                return folders.map { ModelTreeEntry(type: "directory", path: $0, size: nil, oid: nil, lfs: nil) }
            }
            let builtin = ModelPackages.whisperFolders.first { $0.1 == directory }?.0
            let id = try XCTUnwrap(builtin ?? (directory.isEmpty ? .turbo : ModelID(rawValue: directory)))
            let version = try XCTUnwrap(ModelPackages.version(id, sha + "-" + ModelPackages.tokenizerSHA))
            let source = ModelPackages.sources(version)[directory.isEmpty ? 1 : 0]
            return source.paths.filter { !incomplete.contains(directory) || $0 == "config.json" }.map { path in
                let data = content(path, source: source)
                let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return ModelTreeEntry(type: "file", path: source.remotePath(path), size: Int64(data.count), oid: nil,
                                      lfs: .init(oid: hash))
            }
        }

        private func content(_ path: String, source: ModelSource) -> Data {
            if path == "config.json", source.target == "coreml" {
                let bins = incompatible.contains(source.directory) ? 80 : 128
                return Data("{\"vocab_size\":51866,\"num_mel_bins\":\(bins)}".utf8)
            }
            if path == "AudioEncoder.mlmodelc/weights/weight.bin", changed.contains(source.directory), source.sha == sha {
                return Data([2])
            }
            return Data([1])
        }

        func config(_ file: ModelDownload) async throws -> Data { content(file.path, source: file.source) }

        func download(_ file: ModelDownload, progress: @escaping (Int64) -> Void) async throws -> URL {
            downloads += 1
            let url = root.appendingPathComponent(UUID().uuidString)
            try (corrupt ? Data([0]) : content(file.path, source: file.source)).write(to: url)
            progress(file.size)
            return url
        }
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("models-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    @discardableResult
    private func publish(_ id: ModelID, _ revision: String, disk: ModelDisk) throws -> URL {
        let model = try XCTUnwrap(ModelPackages.version(id, revision))
        let folder = try XCTUnwrap(disk.folder(id, revision: revision))
        try writeTestModel(model, at: folder)
        return folder
    }

    func testLegacyJSONAndStrictPaths() throws {
        for value in ["..", ".hidden", "a/b", "a%2fb", "a\\b", "a\n", "кириллица", String(repeating: "x", count: 129)] {
            XCTAssertNil(ModelID(rawValue: value))
        }
        let id = try XCTUnwrap(ModelID(rawValue: "openai_whisper-large-v4_626MB"))
        XCTAssertEqual(try ProcessingJSON.decode(ModelID.self, from: ProcessingJSON.encode(id)), id)
        XCTAssertEqual(try ProcessingJSON.encode(ModelID.turbo), Data(#""large-v3-turbo""#.utf8))
        let disk = ModelDisk(root: try temporaryRoot())
        XCTAssertNil(disk.folder(id, revision: "../" + revision))
        XCTAssertNil(disk.folder(.diarizer, revision: revision))
        XCTAssertNil(disk.folder(.turbo, revision: revision.uppercased()))
        XCTAssertNil(disk.folder(.turbo, revision: sha))
        for url in ["http://huggingface.co/a", "https://huggingface.co.evil.example/a",
                    "https://huggingface.co@elsewhere.test/a", "https://huggingface.co:8443/a"] {
            XCTAssertFalse(HuggingFaceModels.allowed(try XCTUnwrap(URL(string: url)), storage: true))
        }
        for host in ["cas-bridge.xethub.hf.co", "us.aws.cdn.hf.co", "eu.aws.cdn.hf.co", "cdn-lfs-us-1.hf.co", "cdn-lfs.huggingface.co"] {
            let storage = try XCTUnwrap(URL(string: "https://\(host)/xet-bridge-us/abc?X-Amz-Signature=x"))
            XCTAssertFalse(HuggingFaceModels.allowed(storage, storage: false), host)
            XCTAssertTrue(HuggingFaceModels.allowed(storage, storage: true), host)
        }
        for url in ["https://hf.co.evil.example/a", "https://evilhf.co/a", "https://hf.co/a", "http://us.aws.cdn.hf.co/a",
                    "https://us.aws.cdn.hf.co:8443/a", "https://cdn.huggingface.co.example/a"] {
            XCTAssertFalse(HuggingFaceModels.allowed(try XCTUnwrap(URL(string: url)), storage: true), url)
        }
    }

    func testActiveBundledFallbackAndExactRevision() throws {
        let disk = ModelDisk(root: try temporaryRoot())
        let legacy = try XCTUnwrap(ModelPackages.bundled(.turbo))
        let oldFolder = try publish(.turbo, legacy, disk: disk)
        let newFolder = try publish(.turbo, revision, disk: disk)
        XCTAssertEqual(disk.installed(.turbo)?.revision, legacy)
        try ProcessingJSON.write(ModelDisk.Active(revision: revision), to: disk.activeURL(.turbo))
        XCTAssertEqual(disk.installed(.turbo)?.revision, revision)
        XCTAssertEqual(disk.installed(.turbo, revision: legacy)?.revision, legacy)
        try FileManager.default.removeItem(at: newFolder.appendingPathComponent("coreml/config.json"))
        XCTAssertNil(disk.installed(.turbo, revision: revision))
        XCTAssertEqual(disk.installed(.turbo)?.revision, legacy)
        try FileManager.default.removeItem(at: oldFolder)
        XCTAssertNil(disk.installed(.turbo))
        try publish(.turbo, revision, disk: disk)
        try Data("invalid".utf8).write(to: disk.activeURL(.turbo))
        XCTAssertEqual(disk.installed(.turbo)?.revision, revision)
    }

    func testCatalogComparesModelFilesAndChecksNewFolders() async throws {
        let root = try temporaryRoot()
        let remote = Remote(root: root, sha: sha)
        let store = ModelStore(root: root, remote: remote)
        let turbo = ModelPackages.whisperFolders[0].1
        let large = ModelPackages.whisperFolders[1].1
        let new = "openai_whisper-large-v4_626MB"
        let english = "openai_whisper-whatever.en"
        let incomplete = "openai_whisper-incomplete"
        let incompatible = "openai_whisper-incompatible"
        remote.folders = [turbo, large, new, english, incomplete, incompatible, "distil-whisper_large-v4", ".github",
                          // Давно лежат в репозитории: не новые и не «неподходящие»
                          "openai_whisper-large-v3_turbo", "openai_whisper-tiny", "distil-whisper_distil-large-v3"]
        remote.changed = [turbo]
        remote.incomplete = [incomplete]
        remote.incompatible = [incompatible]
        for id in [ModelID.turbo, .large] {
            try publish(id, XCTUnwrap(ModelPackages.bundled(id)), disk: store.disk)
        }
        try await store.checkModels(report: report)
        let url = store.disk.directory.appendingPathComponent("catalog.json")
        let result = try ProcessingJSON.read(ModelCatalogSnapshot.self, from: url)
        XCTAssertEqual(result.unsupportedCount, 4)
        XCTAssertEqual(Set(result.models.map(\.id.rawValue)), ["large-v3-turbo", new])
        XCTAssertEqual(result.models.first { $0.id == .turbo }?.kind, .update)
        XCTAssertEqual(result.models.first { $0.id.rawValue == new }?.kind, .new)
        XCTAssertEqual(result.models.map(\.revision), [revision, revision])
        XCTAssertGreaterThan(result.models[0].sizeBytes, 20)
        XCTAssertEqual(remote.downloads, 0)
        XCTAssertFalse(remote.requests.contains(english))
    }

    func testInstallIsTransactionalAndRemoveHonorsUseLock() async throws {
        let root = try temporaryRoot()
        let remote = Remote(root: root, sha: sha)
        let store = ModelStore(root: root, remote: remote)
        let legacy = try XCTUnwrap(ModelPackages.bundled(.turbo))
        let oldFolder = try publish(.turbo, legacy, disk: store.disk)
        let newFolder = try XCTUnwrap(store.disk.folder(.turbo, revision: revision))
        let active = store.disk.activeURL(.turbo)
        try ProcessingJSON.write(ModelDisk.Active(revision: legacy), to: active)

        let noSpace = ModelStore(root: root, remote: remote) { _, _, _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        do {
            try await noSpace.install(.turbo, revision: revision, report: report) { _, _ in }
            XCTFail("Ожидалась ошибка свободного места.")
        } catch { XCTAssertEqual(remote.downloads, 0) }

        remote.corrupt = true
        do {
            try await store.install(.turbo, revision: revision, report: report) { _, _ in }
            XCTFail("Ожидалась ошибка контрольной суммы.")
        } catch { XCTAssertEqual((error as? ProcessingIssue)?.code, "model_install") }
        remote.corrupt = false

        let cancellation = RunControl(check: {
            if remote.downloads > 1 { throw ProcessingStop.cancel }
        }, progress: { _ in })
        do {
            try await store.install(.turbo, revision: revision, report: cancellation) { _, _ in }
            XCTFail("Ожидалась отмена загрузки.")
        } catch { XCTAssertTrue(error is ProcessingStop) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: newFolder.path))
        XCTAssertEqual(store.disk.installed(.turbo)?.revision, legacy)

        try await store.install(.turbo, revision: revision, report: report) { _, _ in }
        XCTAssertEqual(store.disk.installed(.turbo)?.revision, revision)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldFolder.path))
        do {
            let (_, lock) = try store.acquire(.turbo, revision: revision)
            XCTAssertThrowsError(try store.remove(.turbo, revision: revision, report: report)) {
                XCTAssertEqual(($0 as? ProcessingIssue)?.code, "model_busy")
            }
            withExtendedLifetime(lock) {}
        }
        try store.remove(.turbo, revision: revision, report: report)
        XCTAssertEqual(store.disk.installed(.turbo)?.revision, legacy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newFolder.path))
    }
}
