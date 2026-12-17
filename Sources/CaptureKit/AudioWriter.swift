import AudioToolbox
import AVFoundation
import Foundation

final class AACWriter {
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let output: AVAudioCompressedBuffer
    private let file: StreamingADTSWriter
    private var closed = false
    let primingFrames: UInt32

    init(url: URL, bitrate: Int) throws {
        let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 2, mBytesPerPacket: 0, mFramesPerPacket: 1024,
            mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let target = AVAudioFormat(streamDescription: &description),
              let encoder = AVAudioConverter(from: source, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 4096) else {
            throw CaptureError.invalid("Системный AAC-кодировщик недоступен")
        }
        encoder.bitRate = bitrate
        let maximum = encoder.maximumOutputPacketSize
        guard maximum > 0, maximum <= StreamingADTSWriter.maximumPacketBytes else {
            throw CaptureError.invalid("Некорректный максимальный размер пакета AAC")
        }
        converter = encoder
        self.input = input
        output = AVAudioCompressedBuffer(format: target, packetCapacity: 8, maximumPacketSize: maximum)
        primingFrames = encoder.primeInfo.leadingFrames
        file = try StreamingADTSWriter(url: url)
    }

    func write(_ samples: UnsafePointer<Float>, count: Int) throws {
        guard !closed, count >= 0 else { throw CaptureError.invalid("AAC-файл закрыт или неверный размер PCM") }
        if count > 0 { try convert(samples: samples, count: count, ending: false) }
    }

    private func convert(samples: UnsafePointer<Float>?, count: Int, ending: Bool) throws {
        var position = 0
        while true {
            var error: NSError?
            output.packetCount = 0
            let status = converter.convert(to: output, error: &error) { requested, state in
                guard let samples, position < count else {
                    state.pointee = ending ? .endOfStream : .noDataNow
                    return nil
                }
                let supplied = min(Int(requested), min(Int(self.input.frameCapacity), count - position))
                guard supplied > 0 else { state.pointee = .noDataNow; return nil }
                self.input.floatChannelData![0].update(from: samples + position, count: supplied)
                self.input.frameLength = AVAudioFrameCount(supplied)
                position += supplied
                state.pointee = .haveData
                return self.input
            }
            if let error { throw error }
            if status == .error { throw CaptureError.invalid("Ошибка кодирования AAC") }
            if output.packetCount > 0 {
                guard let packets = output.packetDescriptions else { throw CaptureError.invalid("Нет описаний пакетов AAC") }
                for index in 0..<Int(output.packetCount) {
                    let packet = packets[index]
                    guard packet.mStartOffset >= 0,
                          packet.mStartOffset + Int64(packet.mDataByteSize) <= Int64(output.byteLength) else {
                        throw CaptureError.invalid("Некорректные границы пакета AAC")
                    }
                    try file.write(packet: output.data.advanced(by: Int(packet.mStartOffset)), count: Int(packet.mDataByteSize))
                }
            }
            if status != .haveData {
                guard position == count else { throw CaptureError.invalid("AAC-кодировщик не принял весь PCM") }
                return
            }
        }
    }

    func close() throws {
        guard !closed else { return }
        closed = true
        do { try convert(samples: nil, count: 0, ending: true) }
        catch { try? file.close(); throw error }
        try file.close()
    }
}

// Вся конверсия и файловый ввод-вывод идут на одной очереди, вне IOProc.
final class PairedAudioWriter {
    let ring: AudioRing
    private let queue = DispatchQueue(label: "CallRecorder.audio-writer", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var timer: DispatchSourceTimer?
    private let mic: AACWriter
    private let system: AACWriter
    private let converter = StereoPCMConverter()
    private var generation: UInt64?
    private var timeline = CaptureTimeline()
    private var frameCount: Int64 = 0
    private var failure: Error?
    private var closed = false
    private let hostTicksPerSecond: Double
    private let silence: UnsafeMutablePointer<Float>

    init(directory: URL, config: CaptureConfig, ring: AudioRing) throws {
        self.ring = ring
        mic = try AACWriter(url: directory.appendingPathComponent("mic.aac"), bitrate: config.bitrate)
        system = try AACWriter(url: directory.appendingPathComponent("system.aac"), bitrate: config.bitrate)
        guard mic.primingFrames == system.primingFrames else { throw CaptureError.invalid("Задержки кодировщиков различаются") }
        try EncodingInfo(primingFrames: mic.primingFrames).save(in: directory)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        hostTicksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)
        silence = .allocate(capacity: 4096)
        silence.initialize(repeating: 0, count: 4096)
    }

    deinit { silence.deallocate() }

    func start() {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(3))
        source.setEventHandler { [weak self] in self?.pump() }
        timer = source
        source.resume()
    }

    var snapshot: (frames: Int64, error: Error?) { queue.sync { (frameCount, failure) } }

    func finish(missingUntilHostTime: UInt64? = nil) throws -> Int64 {
        ring.flushProducer() // Producer уже остановлен; публикуем последний неполный блок.
        timer?.cancel()
        timer = nil
        return try queue.sync {
            guard !closed else {
                if let failure { throw failure }
                return frameCount
            }
            closed = true
            pump()
            do { try flushConverter() } catch { failure = failure ?? error }
            do {
                try writeSilence(frames: timeline.finish(totalLoss: ring.lostOutputFrames,
                    untilHostTime: missingUntilHostTime.map { Double($0) / hostTicksPerSecond }))
            } catch { failure = failure ?? error }
            do { try mic.close() } catch { failure = failure ?? error }
            do { try system.close() } catch { failure = failure ?? error }
            if let failure { throw failure }
            return frameCount
        }
    }

    private func pump() {
        guard failure == nil else { return }
        do {
            while let slot = ring.front() {
                try consume(ring.samples(at: slot.index), metadata: slot.metadata)
                ring.pop()
            }
            if ring.error != 0 { throw CaptureError.audio("Неверный формат аудиобуфера", ring.error) }
        } catch { failure = error }
    }

    private func consume(_ samples: UnsafePointer<Float>, metadata: AudioRing.Metadata) throws {
        let gap = timeline.advance(metadata, ticksPerSecond: hostTicksPerSecond)
        if generation != metadata.generation || gap > 0 {
            try flushConverter()
            try writeSilence(frames: gap)
            generation = metadata.generation
        }
        try converter.consume(samples, frames: metadata.frames, rate: metadata.rate, emit: write)
    }

    private func flushConverter() throws {
        try converter.flush(emit: write)
    }

    private func write(_ buffer: AVAudioPCMBuffer) throws {
        guard let channels = buffer.floatChannelData else { return }
        let count = Int(buffer.frameLength)
        try mic.write(channels[0], count: count)
        try system.write(channels[1], count: count)
        frameCount += Int64(count)
    }

    private func writeSilence(frames: Int64) throws {
        var remaining = frames
        while remaining > 0 {
            let count = Int(min(remaining, 4096))
            try mic.write(silence, count: count)
            try system.write(silence, count: count)
            frameCount += Int64(count)
            remaining -= Int64(count)
        }
    }
}
