import AudioToolbox
import Foundation

struct ADTSHeader: Equatable {
    let frequencyIndex: UInt8
    let channels: UInt32
    let objectType: UInt8
    let headerBytes: Int
    let frameBytes: Int

    init(_ bytes: Data) throws {
        self = try bytes.withUnsafeBytes { try ADTSHeader($0.bindMemory(to: UInt8.self)) }
    }

    static func hasValidStructure(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.count >= 7, bytes[0] == 0xff, bytes[1] & 0xf6 == 0xf0 else { return false }
        let length = Int(bytes[3] & 3) << 11 | Int(bytes[4]) << 3 | Int(bytes[5] >> 5)
        return length > (bytes[1] & 1 == 1 ? 7 : 9)
    }

    init(_ bytes: UnsafeBufferPointer<UInt8>) throws {
        guard Self.hasValidStructure(bytes) else { throw CaptureError.invalid("Повреждён заголовок ADTS") }
        frequencyIndex = (bytes[2] >> 2) & 15
        objectType = (bytes[2] >> 6) + 1
        channels = UInt32(bytes[2] & 1) << 2 | UInt32(bytes[3] >> 6)
        headerBytes = bytes[1] & 1 == 1 ? 7 : 9
        frameBytes = Int(bytes[3] & 3) << 11 | Int(bytes[4]) << 3 | Int(bytes[5] >> 5)
        guard frequencyIndex == 3, channels == 1, objectType == 2, bytes[6] & 3 == 0 else {
            throw CaptureError.invalid("Ожидается ADTS AAC-LC, моно, 48 кГц")
        }
    }
}

// Окно 64 КиБ; возвращаем заимствованный пакет до следующего next(), без аллокаций.
private final class ADTSReader {
    private let file: Int32
    private let buffer: UnsafeMutablePointer<UInt8>
    private var position = 0
    private var count = 0
    private var ended = false

    init(url: URL) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        file = descriptor
        buffer = .allocate(capacity: 65_536)
    }
    deinit { close(file); buffer.deallocate() }

    private func ensure(_ length: Int) throws -> Bool {
        if count - position >= length { return true }
        if ended { return false }
        let remaining = count - position
        memmove(buffer, buffer + position, remaining)
        count = remaining
        position = 0
        while count < length {
            let received = read(file, buffer + count, 65_536 - count)
            if received < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if received == 0 { ended = true; return false }
            count += received
        }
        return true
    }

    func next() throws -> UnsafeBufferPointer<UInt8>? {
        guard try ensure(7) else { return nil }
        let bytes = UnsafeBufferPointer(start: buffer + position, count: 7)
        guard ADTSHeader.hasValidStructure(bytes) else { ended = true; count = position; return nil }
        let header = try ADTSHeader(bytes)
        guard try ensure(header.frameBytes) else { return nil }
        let result = UnsafeBufferPointer(start: buffer + position + header.headerBytes,
            count: header.frameBytes - header.headerBytes)
        position += header.frameBytes
        return result
    }
}

enum ADTSRemuxer {
    static func packetCount(in url: URL) throws -> Int64 {
        let reader = try ADTSReader(url: url)
        var count: Int64 = 0
        while true {
            let batch: Int64 = try autoreleasepool {
                var batch: Int64 = 0
                while batch < 1024, try reader.next() != nil { batch += 1 }
                return batch
            }
            count += batch
            if batch < 1024 { return count }
        }
    }

    static func remux(source: URL, destination: URL, packets: Int64,
                      validFrames: Int64, primingFrames: UInt32) throws {
        guard packets > 0, validFrames > 0,
              validFrames + Int64(primingFrames) <= packets * 1024 else {
            throw CaptureError.invalid("Недостаточно полных AAC-пакетов для восстановления")
        }
        var format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 2, mBytesPerPacket: 0, mFramesPerPacket: 1024,
            mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        var output: AudioFileID?
        try checkAudio(AudioFileCreateWithURL(destination as CFURL, kAudioFileM4AType,
            &format, .eraseFile, &output), "Создание m4a")
        guard let output else { throw CaptureError.invalid("Не создан m4a") }
        var closed = false
        defer { if !closed { AudioFileClose(output) } }
        // AudioFile ожидает ESDescriptor, а не только два байта AudioSpecificConfig.
        let specific: [UInt8] = [0x05, 0x02, 0x11, 0x88] // AAC-LC / 48000 / mono.
        let decoder: [UInt8] = [0x04, 0x11, 0x40, 0x15, 0x00, 0x20, 0x00,
            0, 0, 0, 0, 0, 0, 0, 0] + specific
        let cookie: [UInt8] = [0x03, 0x19, 0, 1, 0] + decoder + [0x06, 0x01, 0x02]
        try cookie.withUnsafeBytes { bytes in
            try checkAudio(AudioFileSetProperty(output, kAudioFilePropertyMagicCookieData,
                UInt32(bytes.count), bytes.baseAddress!), "AAC cookie")
        }
        let reader = try ADTSReader(url: source)
        let capacity = 262_144
        let payload = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        let descriptions = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1024)
        defer { payload.deallocate(); descriptions.deallocate() }
        var index: Int64 = 0
        var byteCount = 0
        var packetCount = 0
        func flush() throws {
            guard packetCount > 0 else { return }
            var written = UInt32(packetCount)
            try checkAudio(AudioFileWritePackets(output, false, UInt32(byteCount), descriptions,
                index - Int64(packetCount), &written, payload), "Копирование блока AAC")
            guard written == packetCount else { throw CaptureError.audio("Неполная запись AAC", kAudioFileUnspecifiedError) }
            byteCount = 0
            packetCount = 0
        }
        while index < packets {
            guard let packet = try reader.next() else { throw CaptureError.invalid("ADTS изменился во время ремукса") }
            if packetCount == 1024 || byteCount + packet.count > capacity { try flush() }
            payload.advanced(by: byteCount).copyMemory(from: packet.baseAddress!, byteCount: packet.count)
            descriptions[packetCount] = AudioStreamPacketDescription(mStartOffset: Int64(byteCount),
                mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
            byteCount += packet.count
            packetCount += 1
            index += 1
        }
        try flush()
        var table = AudioFilePacketTableInfo(mNumberValidFrames: validFrames,
            mPrimingFrames: Int32(primingFrames),
            mRemainderFrames: Int32(packets * 1024 - validFrames - Int64(primingFrames)))
        try checkAudio(AudioFileSetProperty(output, kAudioFilePropertyPacketTableInfo,
            UInt32(MemoryLayout.size(ofValue: table)), &table), "Длительность m4a")
        let status = AudioFileClose(output)
        closed = true
        try checkAudio(status, "Закрытие m4a")
        try MP4Timing.setPresentation(url: destination, frames: validFrames, priming: primingFrames)
    }
}

public enum CaptureRecovery {
    private static let failureMarker = ".recovery-failed.json"

    public static func unfinished(in recordingsRoot: URL) -> [URL] {
        let directories = (try? FileManager.default.contentsOfDirectory(at: recordingsRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
        return directories.filter { directory in
            guard let attributes = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  attributes.isDirectory == true, attributes.isSymbolicLink != true else { return false }
            guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent(failureMarker).path) else { return false }
            if let manifest = try? CaptureManifest.read(in: directory) { return manifest.status == "recording" }
            return FileManager.default.fileExists(atPath: directory.appendingPathComponent("capture.json").path)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public static func recover(directory: URL) throws -> CaptureResult {
        do {
            let manifest = try CaptureManifest.read(in: directory)
            if manifest.status == "finalized" {
                for name in ["mic.m4a", "system.m4a"] {
                    guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) else {
                        throw CaptureError.invalid("Отсутствует \(name)")
                    }
                }
                cleanup(in: directory)
                return manifest.result(in: directory)
            }
            return try finalize(directory: directory, manifest: manifest, exactFrames: nil)
        } catch {
            var permanent = error is DecodingError
            if case CaptureError.invalid = error { permanent = true }
            if let error = error as? CocoaError, [.fileReadCorruptFile, .fileReadNoSuchFile].contains(error.code) { permanent = true }
            if let error = error as? POSIXError, error.code == .ENOENT { permanent = true }
            // Ошибки диска/доступа допускают повтор; невосстановимый префикс отправляем в карантин.
            if permanent {
                let marker = ["status": "failed", "error": error.localizedDescription]
                if let data = try? JSONSerialization.data(withJSONObject: marker, options: [.sortedKeys]) {
                    try? data.write(to: directory.appendingPathComponent(failureMarker), options: .atomic)
                }
            }
            throw error
        }
    }

    static func finalize(directory: URL, manifest: CaptureManifest, exactFrames: Int64?) throws -> CaptureResult {
        let mic = directory.appendingPathComponent("mic.aac")
        let system = directory.appendingPathComponent("system.aac")
        let packets = try min(ADTSRemuxer.packetCount(in: mic), ADTSRemuxer.packetCount(in: system))
        let prime = try EncodingInfo.read(in: directory).primingFrames
        let available = packets * 1024 - Int64(prime)
        let frames = min(exactFrames ?? available, available)
        guard frames > 0 else { throw CaptureError.invalid("В записи ещё нет полных аудиокадров") }
        // Оба исходника сохраняются до атомарной фиксации finalized: повтор после сбоя безопасен.
        for name in ["mic", "system"] {
            let temporary = directory.appendingPathComponent(".\(name).finalizing.m4a")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try ADTSRemuxer.remux(source: directory.appendingPathComponent("\(name).aac"),
                destination: temporary, packets: packets, validFrames: frames, primingFrames: prime)
            let destination = directory.appendingPathComponent("\(name).m4a")
            guard rename(temporary.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        var finalized = manifest
        finalized.status = "finalized"
        finalized.frames = frames
        finalized.endedAt = manifest.startedAt.addingTimeInterval(Double(frames) / Double(manifest.sampleRate))
        try finalized.save(in: directory)
        // Ошибка очистки не делает уже завершённую запись незавершённой.
        cleanup(in: directory)
        return finalized.result(in: directory)
    }

    private static func cleanup(in directory: URL) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        for file in files where file.pathExtension == "aac" ||
            [EncodingInfo.filename, failureMarker, ".mic.finalizing.m4a", ".system.finalizing.m4a"].contains(file.lastPathComponent) {
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { try? fm.removeItem(at: file) }
        }
    }
}
