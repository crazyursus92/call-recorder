import Darwin
import Foundation

func fileError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

final class Directory {
    let descriptor: Int32

    /// Корневая папка из настроек пользователя: сама может быть ссылкой. Внутри неё ссылки не открываем.
    init(_ url: URL) throws {
        guard url.isFileURL, ["", "localhost"].contains(url.host ?? "") else { throw POSIXError(.EINVAL) }
        descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw fileError() }
    }

    init(in directory: Directory, name: String) throws {
        descriptor = openat(directory.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw fileError() }
    }

    deinit { close(descriptor) }

    func names() -> [String] {
        let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { return [] }
        guard let stream = fdopendir(copy) else {
            close(copy)
            return []
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            guard entry.pointee.d_type == DT_DIR || entry.pointee.d_type == DT_UNKNOWN else { continue }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(length), as: UTF8.self)
            }
            names.append(name)
        }
        return names
    }
}

// Дескриптор остаётся открыт при переносе или удалении записи. pread не меняет позицию.
final class LocalFile: @unchecked Sendable {
    let descriptor: Int32
    let info: stat
    var size: Int64 { info.st_size }

    init(in directory: Directory, name: String) throws {
        let fd = openat(directory.descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw fileError() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw POSIXError(.EINVAL)
        }
        self.descriptor = fd
        self.info = info
    }

    deinit { close(descriptor) }

    func read(offset: Int64 = 0, count: Int) throws -> Data {
        var data = Data(count: count)
        let bytes = data.withUnsafeMutableBytes { buffer in
            var result: Int
            repeat { result = pread(descriptor, buffer.baseAddress, count, offset) } while result < 0 && errno == EINTR
            return result
        }
        guard bytes >= 0 else { throw fileError() }
        data.count = bytes
        return data
    }

    func contents(upTo limit: Int) throws -> Data {
        guard size <= limit else { throw POSIXError(.EFBIG) }
        let data = try read(count: Int(size) + 1)
        guard data.count <= limit else { throw POSIXError(.EFBIG) }
        return data
    }
}
