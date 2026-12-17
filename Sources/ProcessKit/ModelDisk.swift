import Darwin
import Foundation

public struct ModelDisk {
    public let directory: URL
    public init(root: URL) { directory = root.appendingPathComponent("models", isDirectory: true) }

    package struct Active: Codable {
        var schema = 1
        let revision: String
        package init(revision: String) { self.revision = revision }
    }

    private struct Settings: Decodable {
        let schema: Int
        let asrModel: ModelID
    }

    package struct Inventory: Codable {
        let revision: String
        let files: [String: Int64]
        package init(revision: String, files: [String: Int64]) { self.revision = revision; self.files = files }
    }

    public var selectedASR: ModelID {
        guard directoryExists(directory), let settings = try? read(Settings.self, at: directory.appendingPathComponent("settings.json")),
              settings.schema == 1, settings.asrModel != .diarizer else { return .turbo }
        return settings.asrModel
    }

    public func parent(_ id: ModelID) -> URL {
        directory.appendingPathComponent(id.engine, isDirectory: true).appendingPathComponent(id.rawValue, isDirectory: true)
    }

    public func prepareParent(_ id: ModelID) throws { try create(parent(id)) }

    public func folder(_ id: ModelID, revision: String) -> URL? {
        guard ModelPackages.version(id, revision) != nil else { return nil }
        return parent(id).appendingPathComponent(revision, isDirectory: true)
    }

    package func activeURL(_ id: ModelID) -> URL { parent(id).appendingPathComponent("active.json") }

    package func active(_ id: ModelID) -> String? {
        guard directoryExists(parent(id)), let pointer = try? read(Active.self, at: activeURL(id)),
              pointer.schema == 1, ModelPackages.version(id, pointer.revision) != nil else { return nil }
        return pointer.revision
    }

    public func installed(_ id: ModelID, revision: String? = nil) -> ModelVersion? {
        guard directoryExists(parent(id)) else { return nil }
        if let revision { return complete(id, revision) }
        if let revision = active(id), let model = complete(id, revision) { return model }
        let bundled = ModelPackages.bundled(id)
        if let bundled, let model = complete(id, bundled) { return model }
        guard id != .diarizer else { return nil }
        let candidates = children(parent(id)).sorted { ($0.date, $0.name) > ($1.date, $1.name) }
        return candidates.lazy.filter { $0.name != bundled }.compactMap { complete(id, $0.name) }.first
    }

    package func installedWhisperIDs() -> Set<ModelID> {
        Set(children(directory.appendingPathComponent("whisperkit")).compactMap { ModelID(rawValue: $0.name) })
    }

    public func inventoryDate(_ model: ModelVersion) -> Date? {
        guard let folder = folder(model.id, revision: model.revision) else { return nil }
        return try? folder.appendingPathComponent("inventory.json")
            .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private func complete(_ id: ModelID, _ revision: String) -> ModelVersion? {
        guard let model = ModelPackages.version(id, revision), let location = folder(id, revision: revision),
              valid(model, at: location) else { return nil }
        return model
    }

    package func valid(_ model: ModelVersion, at location: URL) -> Bool {
        guard directoryExists(location),
              let inventory = try? read(Inventory.self, at: location.appendingPathComponent("inventory.json")),
              inventory.revision == model.revision else { return false }
        if model.id == .diarizer {
            let marker = location.appendingPathComponent(ModelPackages.fluidFolder + "/.fluidaudio-revision")
            guard (try? readData(at: marker)) == Data(model.revision.utf8) else { return false }
        }
        return ModelPackages.sources(model).allSatisfy { source in
            source.paths.allSatisfy { path in
                let relative = source.target + "/" + path
                guard let size = inventory.files[relative], size > 0 else { return false }
                let url = location.appendingPathComponent(relative)
                guard directoryExists(url.deletingLastPathComponent(), inside: location) else { return false }
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                return values?.isRegularFile == true && values?.isSymbolicLink != true
                    && values?.fileSize.map(Int64.init) == size
            }
        }
    }

    private func children(_ url: URL) -> [(name: String, date: Date)] {
        guard directoryExists(url) else { return [] }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        return (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]))?.compactMap { child in
            guard let values = try? child.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true else { return nil }
            return (child.lastPathComponent, values.contentModificationDate ?? .distantPast)
        } ?? []
    }

    // Проверяем компоненты от models вниз. Сам корень приложения может быть задан ссылкой.
    package func directoryExists(_ url: URL, inside boundary: URL? = nil) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isDirectory == true, values?.isSymbolicLink != true else { return false }
        return url.path == (boundary ?? directory).path
            || directoryExists(url.deletingLastPathComponent(), inside: boundary)
    }

    package func create(_ url: URL) throws {
        if directoryExists(url) { return }
        if url.path != directory.path { try create(url.deletingLastPathComponent()) }
        else { try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard directoryExists(url) else {
            throw ProcessingIssue("model_path", "Каталог моделей недоступен.")
        }
    }

    private func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        try ProcessingJSON.decode(type, from: readData(at: url))
    }

    private func readData(at url: URL) throws -> Data {
        let limit = 64 * 1024
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? limit + 1) <= limit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }
}
