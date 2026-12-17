import Darwin
import Foundation

/// Служебные файлы в <root>/api.
public struct APIFiles: Sendable {
    private struct Endpoint: Codable {
        let schema: Int
        let port: UInt16
        let pid: Int32
    }

    public let directory: URL
    public init(root: URL) { directory = root.appendingPathComponent("api", isDirectory: true) }

    public func loadOrCreateToken() throws -> String {
        try withDirectory(create: true) { dir in
            do {
                let file = try privateFile("token", in: dir)
                let bytes = try file.contents(upTo: 64)
                guard bytes.count == 64, bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw POSIXError(.EINVAL) }
                return String(decoding: bytes, as: UTF8.self)
            } catch POSIXError.ENOENT {
                let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
                try publish(Data(token.utf8), as: "token", in: dir, replace: false)
                return token
            }
        }
    }

    public func writeEndpoint(port: UInt16, pid: Int32) throws {
        try withDirectory(create: true) { dir in
            do { _ = try privateFile("endpoint.json", in: dir) } catch POSIXError.ENOENT {}
            let data = try JSONEncoder().encode(Endpoint(schema: 1, port: port, pid: pid))
            try publish(data, as: "endpoint.json", in: dir, replace: true)
        }
    }

    public func removeEndpoint(pid: Int32) {
        try? withDirectory(create: false) { dir in
            let file = try privateFile("endpoint.json", in: dir)
            let endpoint = try JSONDecoder().decode(Endpoint.self, from: file.contents(upTo: 1024))
            var info = stat()
            guard endpoint.schema == 1, endpoint.pid == pid,
                  fstatat(dir.descriptor, "endpoint.json", &info, AT_SYMLINK_NOFOLLOW) == 0,
                  file.info.st_ino == info.st_ino, file.info.st_dev == info.st_dev else { return }
            _ = unlinkat(dir.descriptor, "endpoint.json", 0)
        }
    }

    private func withDirectory<T>(create: Bool, _ work: (Directory) throws -> T) throws -> T {
        let root = try Directory(directory.deletingLastPathComponent())
        if create, mkdirat(root.descriptor, "api", 0o700) != 0, errno != EEXIST { throw fileError() }
        let dir = try Directory(in: root, name: "api")
        var info = stat()
        guard fstat(dir.descriptor, &info) == 0 else { throw fileError() }
        guard info.st_uid == geteuid() else { throw POSIXError(.EPERM) }
        if info.st_mode & 0o7777 != 0o700, fchmod(dir.descriptor, 0o700) != 0 { throw fileError() }

        // Блокировка каталога сериализует создание токена и смену владельца endpoint.
        // Ждём не дольше секунды: застрявший процесс не должен подвесить интерфейс.
        var attempts = 0
        while flock(dir.descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EINTR || errno == EWOULDBLOCK, attempts < 100 else { throw fileError() }
            attempts += 1
            usleep(10_000)
        }
        defer { _ = flock(dir.descriptor, LOCK_UN) }
        return try work(dir)
    }

    private func privateFile(_ name: String, in directory: Directory) throws -> LocalFile {
        let file = try LocalFile(in: directory, name: name)
        guard file.info.st_uid == geteuid(), file.info.st_nlink == 1 else { throw POSIXError(.EPERM) }
        if file.info.st_mode & 0o7777 != 0o600, fchmod(file.descriptor, 0o600) != 0 { throw fileError() }
        return file
    }

    private func publish(_ data: Data, as name: String, in dir: Directory, replace: Bool) throws {
        let temporary = ".\(UUID().uuidString)"
        let fd = openat(dir.descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw fileError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { _ = unlinkat(dir.descriptor, temporary, 0) }
        guard fchmod(fd, 0o600) == 0 else { throw fileError() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        let flags: UInt32 = replace ? 0 : UInt32(RENAME_EXCL)
        guard renameatx_np(dir.descriptor, temporary, dir.descriptor, name, flags) == 0 else { throw fileError() }
    }
}
