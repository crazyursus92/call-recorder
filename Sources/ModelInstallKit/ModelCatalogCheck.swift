import CryptoKit
import Foundation
import ProcessKit

struct ModelTreeEntry: Decodable {
    struct LFS: Decodable { let oid: String }
    let type: String
    let path: String
    let size: Int64?
    let oid: String?
    let lfs: LFS?
}

struct ModelDownload: Equatable {
    let source: ModelSource
    let path: String
    let size: Int64
    let hash: String
    let isLFS: Bool

    var localPath: String { source.target + "/" + path }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.localPath == rhs.localPath && lhs.hash == rhs.hash && lhs.isLFS == rhs.isLFS && lhs.size == rhs.size
    }

    func matches(_ data: Data) -> Bool {
        guard data.count == size else { return false }
        if isLFS { return hex(SHA256.hash(data: data)) == hash }
        var blob = Insecure.SHA1()
        blob.update(data: blobHeader)
        blob.update(data: data)
        return hex(blob.finalize()) == hash
    }

    var blobHeader: Data { Data("blob \(size)\u{0}".utf8) }
    func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}

protocol ModelRemote {
    func latestWhisper() async throws -> String
    func tree(repo: String, sha: String, directory: String, recursive: Bool) async throws -> [ModelTreeEntry]
    func config(_ file: ModelDownload) async throws -> Data
    func download(_ file: ModelDownload, progress: @escaping (Int64) -> Void) async throws -> URL
}

struct ModelCatalogSnapshot: Codable {
    struct Entry: Codable {
        enum Kind: String, Codable { case update, new }
        let id: ModelID
        let title: String
        let revision: String
        let sizeBytes: Int64
        let kind: Kind
    }

    var schema = 1
    let checkedAt: Date
    var unsupportedCount = 0
    var models: [Entry] = []
}

struct ModelCatalogCheck {
    static let configLimit = 64 * 1024
    let disk: ModelDisk
    let remote: ModelRemote

    func files(in source: ModelSource) async throws -> [ModelDownload]? {
        let entries = try await remote.tree(repo: source.repo, sha: source.sha, directory: source.directory, recursive: true)
        var indexed: [String: ModelTreeEntry] = [:]
        for entry in entries where entry.type == "file" {
            guard indexed.updateValue(entry, forKey: entry.path) == nil else {
                throw ProcessingIssue("model_listing", "В списке файлов модели есть повторяющиеся пути.")
            }
        }
        let files = source.paths.compactMap { path -> ModelDownload? in
            guard let entry = indexed[source.remotePath(path)], let size = entry.size, size > 0,
                  let hash = entry.lfs?.oid ?? entry.oid,
                  ModelPackages.sha(hash, length: entry.lfs == nil ? 40 : 64) else { return nil }
            return ModelDownload(source: source, path: path, size: size, hash: hash, isLFS: entry.lfs != nil)
        }
        return files.count == source.paths.count ? files : nil
    }

    func compatible(_ files: [ModelDownload]) async throws -> Bool {
        struct Config: Decodable { let vocabSize: Int; let numMelBins: Int }
        guard let config = files.first(where: { $0.localPath == "coreml/config.json" }),
              config.size <= Self.configLimit else { return false }
        let data = try await remote.config(config)
        guard config.matches(data) else {
            throw ProcessingIssue("model_checksum", "Размер или контрольная сумма config.json не совпали.")
        }
        guard let parsed = try? ProcessingJSON.decode(Config.self, from: data) else { return false }
        return parsed.vocabSize == 51866 && parsed.numMelBins == 128
    }

    func size(_ files: [ModelDownload]) throws -> Int64 {
        try files.reduce(0) { total, file in
            let (next, overflow) = total.addingReportingOverflow(file.size)
            guard !overflow else { throw ProcessingIssue("model_size", "Размер комплекта модели слишком велик.") }
            return next
        }
    }

    func scan(report: RunControl) async throws -> ModelCatalogSnapshot {
        let sha = try await remote.latestWhisper()
        guard ModelPackages.sha(sha) else {
            throw ProcessingIssue("model_revision", "Сервер не вернул точную версию Whisper.")
        }
        try report.check()
        let root = try await remote.tree(repo: ModelPackages.whisperRepo, sha: sha, directory: "", recursive: false)
        let folders = Set(root.filter { $0.type == "directory" && !$0.path.hasPrefix(".") }.map(\.path))
        let known = Dictionary(uniqueKeysWithValues: ModelPackages.whisperFolders.map { ($0.1, $0.0) })
        let installed = disk.installedWhisperIDs()
        let candidates = folders.sorted()
        let revision = sha + "-" + ModelPackages.tokenizerSHA
        var catalog = ModelCatalogSnapshot(checkedAt: Date())
        var tokenizer: [ModelDownload]?
        for (index, folder) in candidates.enumerated() {
            try report.check()
            report.progress(Double(index) / Double(candidates.count))
            let builtin = known[folder]
            if let builtin, !installed.contains(builtin) { continue }
            if builtin == nil, ModelPackages.seenFolders.contains(folder),
               ModelID(rawValue: folder).map(installed.contains) != true { continue }
            guard let id = builtin ?? ModelID(rawValue: folder),
                  let latest = ModelPackages.version(id, revision) else {
                catalog.unsupportedCount += 1
                continue
            }
            let previous = disk.installed(id)
            if builtin != nil && previous == nil { continue }
            if let previous, previous.revision.hasPrefix(sha) { continue }
            let sources = ModelPackages.sources(latest)
            guard let currentFiles = try await files(in: sources[0]) else {
                if builtin == nil { catalog.unsupportedCount += 1 }
                continue
            }
            if builtin == nil, try await !compatible(currentFiles) {
                catalog.unsupportedCount += 1
                continue
            }
            if let previous {
                guard let oldFiles = try await files(in: ModelPackages.sources(previous)[0]) else {
                    throw ProcessingIssue("model_listing", "На сервере отсутствует список файлов установленной версии \(id.rawValue).")
                }
                if oldFiles == currentFiles { continue }
            }
            if tokenizer == nil { tokenizer = try await files(in: sources[1]) }
            guard let tokenizer else { throw ProcessingIssue("model_listing", "На сервере неполный комплект токенизатора.") }
            let name = builtin?.rawValue ?? folder.replacingOccurrences(of: "openai_whisper-", with: "", options: .anchored)
            catalog.models.append(.init(id: id, title: "Whisper " + name, revision: revision,
                sizeBytes: try size(currentFiles + tokenizer), kind: previous == nil ? .new : .update))
        }
        return catalog
    }
}
