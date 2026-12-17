import Darwin
import Foundation

public struct RecordingProcessingLock {
    public enum Failure: Error { case busy, unavailable }
    private let handle: FileHandle

    public init(directory: URL, name: String = ".processing.lock") throws {
        let path = directory.appendingPathComponent(name).path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            throw busy ? Failure.busy : Failure.unavailable
        }
        var held = stat(), current = stat()
        guard fstat(fd, &held) == 0, lstat(path, &current) == 0,
              held.st_mode & S_IFMT == S_IFREG,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino else {
            close(fd)
            throw Failure.unavailable
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

}
