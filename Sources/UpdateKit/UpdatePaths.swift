import Darwin
import Foundation

enum UpdatePaths {
    static let pathError = UpdateError(code: "path", message: "Недопустимый путь к приложению или рабочей папке обновления.")
    static let writeError = UpdateError(code: "permissions", message: "Нет права записи в папку приложения или обновления.")
    static let busy = UpdateError(code: "busy", message: "Другая проверка или установка обновления уже выполняется.")

    static func systemPath(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        guard standardized.isFileURL else { return standardized }
        // Временные пути macOS часто передаются через системные ссылки /var и /tmp.
        for alias in ["/var", "/tmp"] where standardized.path == alias || standardized.path.hasPrefix(alias + "/") {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: alias)) == "private" + alias {
                return URL(fileURLWithPath: "/private" + standardized.path, isDirectory: standardized.hasDirectoryPath)
            }
        }
        return standardized
    }

    static func status(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw pathError }
        return info
    }

    static func require(_ url: URL, type: mode_t) throws {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else { throw pathError }
        var parent = url.deletingLastPathComponent()
        while parent.path != "/" {
            guard try status(parent).st_mode & S_IFMT == S_IFDIR else { throw pathError }
            parent.deleteLastPathComponent()
        }
        guard try status(url).st_mode & S_IFMT == type else { throw pathError }
    }

    static func work(_ directory: URL) throws {
        guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.path.contains("\0") else { throw pathError }
        // Проверяем существующие компоненты до создания папок.
        var existing = directory
        var info = stat()
        while lstat(existing.path, &info) != 0, errno == ENOENT, existing.path != "/" {
            existing.deleteLastPathComponent()
        }
        try require(existing, type: S_IFDIR)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw writeError }
        try require(directory, type: S_IFDIR)
        let work = try status(directory)
        guard work.st_uid == geteuid(), work.st_mode & 0o022 == 0 else { throw writeError }
    }

    static func location(_ app: URL, work: URL, allowTemporary: Bool) throws {
        try require(app, type: S_IFDIR)
        try require(work, type: S_IFDIR)
        let parent = app.deletingLastPathComponent()
        guard app.pathExtension == "app", app.path != work.path, !work.path.hasPrefix(app.path + "/"),
              !app.path.hasPrefix(work.path + "/") else { throw pathError }
        let parentInfo = try status(parent)
        var volume = statfs()
        guard statfs(parent.path, &volume) == 0 else { throw pathError }
        guard parentInfo.st_mode & 0o222 != 0, access(parent.path, W_OK | X_OK) == 0,
              volume.f_flags & UInt32(MNT_RDONLY) == 0 else { throw writeError }
        guard parentInfo.st_dev == (try status(work)).st_dev, parentInfo.st_dev == (try status(app)).st_dev else {
            // Контракт требует рабочую папку под root и обмен на одном томе.
            throw UpdateError(code: "volume", message: "Приложение и рабочая папка обновления должны быть на одном томе.")
        }
        if !allowTemporary {
            let temporary = ["/private/tmp", "/tmp", "/private/var/tmp", "/var/tmp", "/private/var/folders", "/var/folders"]
            let ejectable = try parent.resourceValues(forKeys: [.volumeIsEjectableKey]).volumeIsEjectable == true
            guard !ejectable, !temporary.contains(where: { app.path.hasPrefix($0 + "/") }) else {
                throw UpdateError(code: "location", message: "Перенесите приложение с образа или из временной папки в постоянную папку.")
            }
        }
    }

    static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    static func readJSON<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        var info = stat()
        if lstat(url.path, &info) != 0, errno == ENOENT { return nil }
        try require(url, type: S_IFREG)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw pathError }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let limit = 2 * 1_048_576
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              let data = try file.read(upToCount: limit + 1), data.count <= limit else { throw pathError }
        return try JSONDecoder().decode(type, from: data)
    }

    static func remove(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) != 0, errno == ENOENT { return }
        try FileManager.default.removeItem(at: url)
    }

    static func attemptID(_ name: String) -> UUID? {
        guard name.hasPrefix("attempt-"), let id = UUID(uuidString: String(name.dropFirst(8))),
              name == "attempt-" + id.uuidString else { return nil }
        return id
    }

    static func attempt(_ id: UUID, in work: URL) -> URL {
        work.appendingPathComponent("attempt-" + id.uuidString, isDirectory: true)
    }

    static func newApp(in attempt: URL) -> URL {
        attempt.appendingPathComponent("app/CallRecorder.app", isDirectory: true)
    }

    static func locked(_ file: URL) throws -> UpdateLock {
        try require(file.deletingLastPathComponent(), type: S_IFDIR)
        return try UpdateLock(file)
    }

    static func swap(_ a: URL, _ b: URL) throws {
        guard renameatx_np(AT_FDCWD, a.path, AT_FDCWD, b.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateError(code: "swap", message: "Не удалось обменять текущую и новую версии приложения.")
        }
    }
}

final class UpdateLock {
    private let fd: Int32

    init(_ url: URL) throws {
        let handle = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard handle >= 0 else { throw UpdatePaths.writeError }
        var info = stat()
        guard fstat(handle, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
            close(handle)
            throw UpdatePaths.pathError
        }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            close(handle)
            throw UpdatePaths.busy
        }
        fd = handle
    }

    deinit { close(fd) }
}
