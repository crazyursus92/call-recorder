import CryptoKit
import Darwin
import Foundation
import ProcessKit
import ProcessingLock

public final class ModelUseLock {
    private let handle: FileHandle

    init(parent: URL, revision: String, removing: Bool) throws {
        let path = parent.appendingPathComponent(".use-" + revision + ".lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw RecordingProcessingLock.Failure.unavailable }
        guard flock(fd, (removing ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            if busy { throw ProcessingIssue("model_busy", "Комплект модели сейчас используется. Повторите позже.") }
            throw RecordingProcessingLock.Failure.unavailable
        }
        var held = stat(), current = stat()
        guard fstat(fd, &held) == 0, lstat(path, &current) == 0, held.st_mode & S_IFMT == S_IFREG,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino else {
            close(fd)
            throw RecordingProcessingLock.Failure.unavailable
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

public struct ModelStore {
    public let disk: ModelDisk
    private let remote: ModelRemote
    private let capacity: (URL, URL, Int64, Int64) throws -> Void

    public init(root: URL) { self.init(root: root, remote: HuggingFaceModels(), capacity: Self.checkSpace) }

    init(root: URL, remote: ModelRemote, capacity: @escaping (URL, URL, Int64, Int64) throws -> Void = Self.checkSpace) {
        disk = ModelDisk(root: root)
        self.remote = remote
        self.capacity = capacity
    }

    public func acquire(_ id: ModelID, revision: String?) throws -> (ModelVersion, ModelUseLock) {
        if let model = disk.installed(id, revision: revision) {
            let lock: ModelUseLock
            do { lock = try ModelUseLock(parent: disk.parent(id), revision: model.revision, removing: false) }
            catch let issue as ProcessingIssue where issue.code == "model_busy" {
                throw RecordingProcessingLock.Failure.busy
            }
            if disk.installed(id, revision: model.revision) != nil { return (model, lock) }
        }
        let label = revision.map { " (\($0))" } ?? ""
        throw ProcessingIssue("model_missing", "Установите модель \(id.rawValue)\(label).")
    }

    public func checkModels(report: RunControl) async throws {
        let catalog = try await ModelCatalogCheck(disk: disk, remote: remote).scan(report: report)
        try report.check()
        try disk.create(disk.directory)
        try ProcessingJSON.write(catalog, to: disk.directory.appendingPathComponent("catalog.json"))
    }

    public func install(_ id: ModelID, revision: String?, report: RunControl,
                        validate: (URL, ModelID) async throws -> Void) async throws {
        let model = try ModelPackages.installationVersion(id, revision: revision)
        guard let target = disk.folder(id, revision: model.revision) else { throw ModelPackages.badVersion() }
        let fm = FileManager.default
        let parent = disk.parent(id)
        try disk.create(parent)
        let lock = try RecordingProcessingLock(directory: parent, name: ".install.lock")
        defer { withExtendedLifetime(lock) {} }
        if disk.valid(model, at: target) {
            try report.check()
            try activate(model)
            return
        }

        let catalog = ModelCatalogCheck(disk: disk, remote: remote)
        var files: [ModelDownload] = []
        for source in ModelPackages.sources(model) {
            try report.check()
            guard let listed = try await catalog.files(in: source) else {
                throw ProcessingIssue("model_install", "Комплект модели неполон на сервере.")
            }
            files += listed
        }
        let total = try catalog.size(files)
        try capacity(parent, fm.temporaryDirectory, total, files.map(\.size).max() ?? 0)
        if ModelPackages.isNew(id), try await !catalog.compatible(files) {
            throw ProcessingIssue("model_install", "Эта модель Whisper требует новую версию программы.")
        }
        try report.check()
        let temporary = parent.appendingPathComponent(".install-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        var downloaded: Int64 = 0
        var sizes: [String: Int64] = [:]
        for file in files {
            try report.check()
            let offset = downloaded
            let location = try await remote.download(file) { bytes in
                report.progress(min(0.99, Double(offset + min(bytes, file.size)) / Double(total)))
            }
            defer { try? fm.removeItem(at: location) }
            try verify(location, file: file, report: report)
            let destination = temporary.appendingPathComponent(file.localPath)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: location, to: destination)
            sizes[file.localPath] = file.size
            downloaded += file.size
            report.progress(min(0.99, Double(downloaded) / Double(total)))
        }
        if id == .diarizer {
            let marker = temporary.appendingPathComponent(ModelPackages.fluidFolder + "/.fluidaudio-revision")
            try Data(model.revision.utf8).write(to: marker)
        }
        try await validate(temporary, id)
        try ProcessingJSON.write(ModelDisk.Inventory(revision: model.revision, files: sizes),
                                 to: temporary.appendingPathComponent("inventory.json"))
        guard disk.valid(model, at: temporary) else {
            throw ProcessingIssue("model_install", "Проверка комплекта модели не прошла.")
        }

        let use = try ModelUseLock(parent: parent, revision: model.revision, removing: true)
        defer { withExtendedLifetime(use) {} }
        try report.check()
        let replacing = fm.fileExists(atPath: target.path)
        if replacing {
            try swap(temporary, target)
        } else {
            try fm.moveItem(at: temporary, to: target)
        }
        do {
            try activate(model)
        } catch {
            if replacing { try swap(temporary, target) }
            else { try fm.removeItem(at: target) }
            throw error
        }
    }

    public func remove(_ id: ModelID, revision: String, report: RunControl) throws {
        guard let target = disk.folder(id, revision: revision) else { throw ModelPackages.badVersion() }
        let parent = disk.parent(id)
        guard disk.directoryExists(target) else {
            throw ProcessingIssue("model_missing", "Комплект модели \(id.rawValue) не найден.")
        }
        let lock = try RecordingProcessingLock(directory: parent, name: ".install.lock")
        let use = try ModelUseLock(parent: parent, revision: revision, removing: true)
        defer { withExtendedLifetime((lock, use)) {} }
        try report.check()
        // Переименование убирает комплект из выбора сразу. Устаревший указатель
        // без комплекта обрабатывается так же, как при удалении папки с диска.
        let removed = parent.appendingPathComponent(".removed-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.moveItem(at: target, to: removed)
        if disk.active(id) == revision { try? FileManager.default.removeItem(at: disk.activeURL(id)) }
        try FileManager.default.removeItem(at: removed)
    }

    private func activate(_ model: ModelVersion) throws {
        try ProcessingJSON.write(ModelDisk.Active(revision: model.revision), to: disk.activeURL(model.id))
    }

    private func swap(_ a: URL, _ b: URL) throws {
        guard renameatx_np(AT_FDCWD, a.path, AT_FDCWD, b.path, UInt32(RENAME_SWAP)) == 0 else {
            throw ProcessingIssue("model_install", "Не удалось заменить комплект модели.")
        }
    }

    private static func checkSpace(_ target: URL, _ temp: URL, _ total: Int64, _ largest: Int64) throws {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityKey, .volumeIdentifierKey]
        let destination = try target.resourceValues(forKeys: keys)
        let temporary = try temp.resourceValues(forKeys: keys)
        let sameVolume = destination.volumeIdentifier?.isEqual(temporary.volumeIdentifier) == true
        guard let available = destination.volumeAvailableCapacity, Int64(available) >= total,
              sameVolume || Int64(temporary.volumeAvailableCapacity ?? 0) >= largest else {
            throw ProcessingIssue("model_install", "Недостаточно свободного места для загрузки комплекта модели.")
        }
    }

    private func verify(_ url: URL, file: ModelDownload, report: RunControl) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var count: Int64 = 0
        var sha256 = SHA256()
        var blob = Insecure.SHA1()
        blob.update(data: file.blobHeader)
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try report.check()
            count += Int64(data.count)
            guard count <= file.size else { break }
            if file.isLFS { sha256.update(data: data) } else { blob.update(data: data) }
        }
        let actual = file.isLFS ? file.hex(sha256.finalize()) : file.hex(blob.finalize())
        guard count == file.size, actual == file.hash else {
            throw ProcessingIssue("model_install", "Размер или контрольная сумма файла модели не совпали.")
        }
    }
}
