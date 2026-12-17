import AudioToolbox
import Foundation
import ProcessKit

final class RecordingAudio {
    private let file: ExtAudioFileRef
    private let track: String
    private let sourceRate: Double
    private let sourceFrames: Int64
    private static let rate = 16_000.0

    init(_ url: URL) throws {
        track = url.lastPathComponent
        var opened: ExtAudioFileRef?
        try Self.check(ExtAudioFileOpenURL(url as CFURL, &opened), step: "open", track: track)
        guard let opened else { throw Self.issue("open", track: track, status: -1) }
        do {
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileDataFormat, &size, &format),
                           step: "format", track: track)
            var length: Int64 = 0
            size = UInt32(MemoryLayout<Int64>.size)
            try Self.check(ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileLengthFrames, &size, &length),
                           step: "length", track: track)
            guard format.mSampleRate.isFinite, format.mSampleRate > 0, format.mChannelsPerFrame == 1, length >= 0 else {
                throw ProcessingIssue("invalid_recording", "Некорректный формат дорожки \(track).")
            }
            var output = AudioStreamBasicDescription(mSampleRate: Self.rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
                mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
            try Self.check(ExtAudioFileSetProperty(opened, kExtAudioFileProperty_ClientDataFormat,
                                                  UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &output),
                           step: "convert", track: track)
            file = opened
            sourceFrames = length
            sourceRate = format.mSampleRate
        } catch {
            ExtAudioFileDispose(opened)
            throw error
        }
    }

    deinit { ExtAudioFileDispose(file) }

    func read(from start: Double, to end: Double, report: RunControl) throws -> [Float] {
        let duration = Double(sourceFrames) / sourceRate
        let first = min(duration, start), last = min(duration, end)
        guard first < last else { return [] }
        if first > 0 {
            try Self.check(ExtAudioFileSeek(file, min(sourceFrames, Int64(first * sourceRate))),
                           step: "seek", track: track)
        }
        let frames = (last - first) * Self.rate
        guard frames < Double(Int32.max) else { throw Self.issue("length", track: track, status: -1) }
        let limit = Int(frames.rounded(.up))
        var result: [Float] = []
        result.reserveCapacity(limit)
        var chunk = [Float](repeating: 0, count: min(limit, 16_000))
        while result.count < limit {
            try report.check()
            var count = UInt32(min(chunk.count, limit - result.count))
            let status = chunk.withUnsafeMutableBufferPointer { pcm in
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                    mDataByteSize: count * 4, mData: pcm.baseAddress))
                return ExtAudioFileRead(file, &count, &buffers)
            }
            try Self.check(status, step: "read", track: track)
            if count == 0 { break }
            result.append(contentsOf: chunk.prefix(Int(count)))
        }
        return result
    }

    private static func check(_ status: OSStatus, step: String, track: String) throws {
        guard status == noErr else { throw issue(step, track: track, status: status) }
    }

    private static func issue(_ step: String, track: String, status: OSStatus) -> ProcessingIssue {
        ProcessingIssue("audio_decode", "Не удалось декодировать \(track) (\(step), OSStatus \(status)).")
    }
}
