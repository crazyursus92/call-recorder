import Foundation

// AudioFile пишет iTunSMPB, но не elst: добавляем стандартную монтажную длительность.
// moov копируется блоками в конец файла; mdat и смещения AAC-пакетов не меняются.
enum MP4Timing {
    private struct Atom {
        let start: UInt64
        let size: UInt64
        let header: UInt64
        let type: String
        var body: UInt64 { start + header }
        var end: UInt64 { start + size }
    }

    static func setPresentation(url: URL, frames: Int64, priming: UInt32) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        guard let moov = try find("moov", file: file, from: 0, to: end),
              moov.header == 8, moov.size + 44 < UInt64(UInt32.max),
              let mvhd = try find("mvhd", file: file, from: moov.body, to: moov.end),
              let trak = try find("trak", file: file, from: moov.body, to: moov.end),
              trak.header == 8,
              let tkhd = try find("tkhd", file: file, from: trak.body, to: trak.end),
              let mdia = try find("mdia", file: file, from: trak.body, to: trak.end),
              let mdhd = try find("mdhd", file: file, from: mdia.body, to: mdia.end) else {
            throw CaptureError.invalid("Неподдерживаемая структура m4a")
        }
        let movieVersion = try read(file, at: mvhd.body, count: 1)[0]
        let trackVersion = try read(file, at: tkhd.body, count: 1)[0]
        let mediaVersion = try read(file, at: mdhd.body, count: 1)[0]
        guard movieVersion <= 1, trackVersion <= 1, mediaVersion <= 1 else {
            throw CaptureError.invalid("Неизвестная версия заголовка m4a")
        }
        let movieScale = try number(file, at: mvhd.body + (movieVersion == 0 ? 12 : 20), bytes: 4)
        let mediaScale = try number(file, at: mdhd.body + (mediaVersion == 0 ? 12 : 20), bytes: 4)
        guard movieScale > 0, mediaScale == 48_000, frames > 0 else { throw CaptureError.invalid("Неверная временная шкала m4a") }
        let duration = UInt64((Double(frames) * Double(movieScale) / Double(mediaScale)).rounded())
        guard (movieVersion == 1 || duration <= UInt32.max), (trackVersion == 1 || duration <= UInt32.max) else {
            throw CaptureError.invalid("Длительность не помещается в заголовок m4a")
        }
        let insertion = tkhd.end
        var edit = Data()
        append(44, bytes: 4, to: &edit); edit.append(Data("edts".utf8))
        append(36, bytes: 4, to: &edit); edit.append(Data("elst".utf8))
        append(0x01000000, bytes: 4, to: &edit)
        append(1, bytes: 4, to: &edit)
        append(duration, bytes: 8, to: &edit)
        append(UInt64(priming), bytes: 8, to: &edit)
        append(0x00010000, bytes: 4, to: &edit)

        try copy(file, from: moov.start, to: end, count: insertion - moov.start)
        try write(file, at: end + insertion - moov.start, data: edit)
        try copy(file, from: insertion, to: end + insertion - moov.start + 44, count: moov.end - insertion)
        func relocated(_ position: UInt64) -> UInt64 { end + position - moov.start + (position >= insertion ? 44 : 0) }
        try put(file, at: end, value: moov.size + 44, bytes: 4)
        try put(file, at: relocated(trak.start), value: trak.size + 44, bytes: 4)
        try put(file, at: relocated(mvhd.body + (movieVersion == 0 ? 16 : 24)),
            value: duration, bytes: movieVersion == 0 ? 4 : 8)
        try put(file, at: relocated(tkhd.body + (trackVersion == 0 ? 20 : 28)),
            value: duration, bytes: trackVersion == 0 ? 4 : 8)
        if let oldEdit = try find("edts", file: file, from: trak.body, to: trak.end) {
            try write(file, at: relocated(oldEdit.start + 4), data: Data("free".utf8))
        }
        try write(file, at: moov.start + 4, data: Data("free".utf8))
        try file.synchronize()
    }

    private static func find(_ type: String, file: FileHandle, from start: UInt64, to end: UInt64) throws -> Atom? {
        var position = start
        while position + 8 <= end {
            let data = try read(file, at: position, count: 8)
            var size = data.prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            var header: UInt64 = 8
            if size == 1 {
                size = try number(file, at: position + 8, bytes: 8)
                header = 16
            } else if size == 0 { size = end - position }
            guard size >= header, size <= end - position else { throw CaptureError.invalid("Повреждён атом m4a") }
            let name = String(decoding: data.suffix(4), as: UTF8.self)
            if name == type { return Atom(start: position, size: size, header: header, type: name) }
            position += size
        }
        return nil
    }

    private static func read(_ file: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        try file.seek(toOffset: offset)
        let bytes = try file.read(upToCount: count) ?? Data()
        guard bytes.count == count else { throw CaptureError.invalid("Оборван заголовок m4a") }
        return bytes
    }

    private static func number(_ file: FileHandle, at offset: UInt64, bytes: Int) throws -> UInt64 {
        try read(file, at: offset, count: bytes).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    private static func append(_ value: UInt64, bytes: Int, to data: inout Data) {
        for index in (0..<bytes).reversed() { data.append(UInt8(truncatingIfNeeded: value >> (index * 8))) }
    }

    private static func put(_ file: FileHandle, at offset: UInt64, value: UInt64, bytes: Int) throws {
        var data = Data()
        append(value, bytes: bytes, to: &data)
        try write(file, at: offset, data: data)
    }

    private static func write(_ file: FileHandle, at offset: UInt64, data: Data) throws {
        try file.seek(toOffset: offset)
        try file.write(contentsOf: data)
    }

    private static func copy(_ file: FileHandle, from source: UInt64, to destination: UInt64, count: UInt64) throws {
        var offset: UInt64 = 0
        while offset < count {
            let bytes = try read(file, at: source + offset, count: Int(min(65_536, count - offset)))
            try write(file, at: destination + offset, data: bytes)
            offset += UInt64(bytes.count)
        }
    }
}
