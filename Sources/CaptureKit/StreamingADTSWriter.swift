import Darwin
import Foundation

// AudioFile ADTS writer удерживает память пропорционально числу пакетов. Здесь файл только дописывается,
// заголовок AAC-LC/48 кГц/mono и пакет помещаются в один фиксированный буфер.
final class StreamingADTSWriter {
    static let maximumPacketBytes = 8191 - 7
    private var descriptor: Int32
    private let buffer: UnsafeMutablePointer<UInt8>

    init(url: URL) throws {
        descriptor = url.withUnsafeFileSystemRepresentation {
            guard let path = $0 else { return -1 }
            return Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        buffer = .allocate(capacity: 8191)
    }

    deinit {
        if descriptor >= 0 { Darwin.close(descriptor) }
        buffer.deallocate()
    }

    func write(packet: UnsafeRawPointer, count: Int) throws {
        guard descriptor >= 0 else { throw CaptureError.invalid("ADTS-файл закрыт") }
        guard (1...Self.maximumPacketBytes).contains(count) else { throw CaptureError.invalid("Пакет AAC не помещается в ADTS") }
        let length = count + 7
        buffer[0] = 0xff; buffer[1] = 0xf1 // MPEG-4, без CRC.
        buffer[2] = 0x4c // AAC-LC, индекс частоты 3 (48000), старший бит каналов 0.
        buffer[3] = 0x40 | UInt8(length >> 11) // mono.
        buffer[4] = UInt8(truncatingIfNeeded: length >> 3)
        buffer[5] = UInt8((length & 7) << 5) | 0x1f
        buffer[6] = 0xfc // buffer fullness=0x7ff, один raw data block.
        UnsafeMutableRawPointer(buffer + 7).copyMemory(from: packet, byteCount: count)
        var written = 0
        while written < length {
            let result = Darwin.write(descriptor, buffer + written, length - written)
            if result < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard result > 0 else { throw POSIXError(.EIO) }
            written += result
        }
    }

    func close() throws {
        guard descriptor >= 0 else { return }
        let file = descriptor
        descriptor = -1
        if Darwin.close(file) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
