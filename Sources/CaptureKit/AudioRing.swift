import CoreAudio
import Darwin

// SPSC, фиксированные блоки. Даже IOProc по одному кадру не расходует слот целиком.
final class AudioRing {
    static let maxFrames = 512
    static let capacity = 768
    static let frameCapacity = maxFrames * capacity // 2,048 с при максимальных 192 кГц.

    struct Metadata {
        var frames: Int = 0
        var rate: Double = 48_000
        var generation: UInt64 = 0
        var hostTime: UInt64 = 0
        var lostFramesBefore: Int64 = 0 // Общий счётчик потерь в выходной шкале 48 кГц.
    }
    private struct Producer {
        var metadata = Metadata()
        var lostOutput: Double = 0
    }
    private let storage: UnsafeMutablePointer<Float>
    private let staging: UnsafeMutablePointer<Float>
    private let metadata: UnsafeMutablePointer<Metadata>
    private let producer: UnsafeMutablePointer<Producer>
    private let counters: UnsafeMutablePointer<Int64>
    private let hostTicksPerSecond: Double

    init() {
        storage = .allocate(capacity: Self.frameCapacity * 2)
        storage.initialize(repeating: 0, count: Self.frameCapacity * 2)
        staging = .allocate(capacity: Self.maxFrames * 2)
        staging.initialize(repeating: 0, count: Self.maxFrames * 2)
        metadata = .allocate(capacity: Self.capacity)
        metadata.initialize(repeating: Metadata(), count: Self.capacity)
        producer = .allocate(capacity: 1)
        producer.initialize(to: Producer())
        counters = .allocate(capacity: 8)
        counters.initialize(repeating: 0, count: 8)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        hostTicksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)
    }

    deinit {
        storage.deallocate(); staging.deallocate(); metadata.deallocate()
        producer.deallocate(); counters.deallocate()
    }

    // OSAtomic сохраняет совместимость с macOS 14.2; все публикации — с memory barrier.
    var error: OSStatus { OSStatus(OSAtomicAdd64Barrier(0, counters + 2)) }
    var lostOutputFrames: Int64 { OSAtomicAdd64Barrier(0, counters + 3) }
    var droppedInputFrames: Int64 { OSAtomicAdd64Barrier(0, counters + 4) }
    var receivedInputFrames: Int64 { OSAtomicAdd64Barrier(0, counters + 5) }
    var callbackCount: Int64 { OSAtomicAdd64Barrier(0, counters + 6) }
    var changedFormatGeneration: UInt64 { UInt64(OSAtomicAdd64Barrier(0, counters + 7)) }
    func fail(_ code: OSStatus) { _ = OSAtomicCompareAndSwap64Barrier(0, Int64(code), counters + 2) }

    // Только producer: IOProc или control после AudioDeviceStop. Без аллокаций и mutex.
    func push(_ buffers: UnsafePointer<AudioBufferList>, micChannels: Int, rate: Double,
              generation: UInt64, hostTime: UInt64, systemChannels: Int = 2) {
        _ = OSAtomicIncrement64Barrier(counters + 6)
        if error != 0 { return }
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffers))
        var totalChannels = 0
        var frames = 0
        for buffer in list {
            let channels = Int(buffer.mNumberChannels)
            totalChannels += channels
            if channels > 0 { frames = max(frames, Int(buffer.mDataByteSize) / (channels * 4)) }
        }
        guard frames > 0 else { return }
        guard micChannels > 0, (1...2).contains(systemChannels), (8_000...192_000).contains(rate) else { fail(-1); return }
        guard totalChannels == micChannels + systemChannels else {
            // Смена BT-профиля: control пересоберёт граф; IOProc не аллоцирует и не вызывает HAL.
            let old = OSAtomicAdd64Barrier(0, counters + 7)
            _ = OSAtomicCompareAndSwap64Barrier(old, Int64(generation), counters + 7)
            return
        }
        _ = OSAtomicAdd64Barrier(Int64(frames), counters + 5)
        let previous = producer.pointee.metadata
        if previous.frames > 0 {
            let expected = Double(previous.hostTime) + Double(previous.frames) / previous.rate * hostTicksPerSecond
            let discontinuous = hostTime > 0 && previous.hostTime > 0 &&
                abs(Double(hostTime) - expected) > 2 * hostTicksPerSecond / rate
            if previous.rate != rate || previous.generation != generation || discontinuous { flushProducer() }
        }
        var offset = 0
        while offset < frames {
            if producer.pointee.metadata.frames == 0 {
                let timestamp = hostTime == 0 ? 0 : hostTime + UInt64((Double(offset) / rate * hostTicksPerSecond).rounded())
                producer.pointee.metadata = Metadata(frames: 0, rate: rate, generation: generation,
                    hostTime: timestamp, lostFramesBefore: lostOutputFrames)
            }
            let pending = producer.pointee.metadata.frames
            let count = min(Self.maxFrames - pending, frames - offset)
            let destination = staging + pending * 2
            destination.update(repeating: 0, count: count * 2)
            var channelOffset = 0
            for buffer in list {
                let channels = Int(buffer.mNumberChannels)
                if let raw = buffer.mData, channels > 0 {
                    let source = raw.assumingMemoryBound(to: Float.self)
                    let available = max(0, min(count, Int(buffer.mDataByteSize) / (channels * 4) - offset))
                    for channel in 0..<channels {
                        let globalChannel = channelOffset + channel
                        // Первый микрофонный канал: пустые каналы интерфейса не снижают уровень голоса.
                        if globalChannel != 0 && globalChannel < micChannels { continue }
                        let track = globalChannel == 0 ? 0 : 1
                        let scale: Float = track == 0 ? 1 : 1 / Float(systemChannels)
                        for frame in 0..<available {
                            destination[frame * 2 + track] += source[(offset + frame) * channels + channel] * scale
                        }
                    }
                }
                channelOffset += channels
            }
            producer.pointee.metadata.frames += count
            offset += count
            if producer.pointee.metadata.frames == Self.maxFrames { flushProducer() }
        }
    }

    func flushProducer() {
        let pending = producer.pointee.metadata
        guard pending.frames > 0 else { return }
        let write = OSAtomicAdd64Barrier(0, counters)
        let read = OSAtomicAdd64Barrier(0, counters + 1)
        if write - read < Self.capacity {
            let slot = Int(write % Int64(Self.capacity))
            (storage + slot * Self.maxFrames * 2).update(from: staging, count: pending.frames * 2)
            metadata[slot] = pending
            _ = OSAtomicIncrement64Barrier(counters)
        } else {
            producer.pointee.lostOutput += Double(pending.frames) * 48_000 / pending.rate
            let total = Int64(producer.pointee.lostOutput.rounded())
            _ = OSAtomicAdd64Barrier(total - lostOutputFrames, counters + 3)
            _ = OSAtomicAdd64Barrier(Int64(pending.frames), counters + 4)
        }
        producer.pointee.metadata.frames = 0
    }

    func front() -> (index: Int, metadata: Metadata)? {
        let read = OSAtomicAdd64Barrier(0, counters + 1)
        guard read < OSAtomicAdd64Barrier(0, counters) else { return nil }
        let slot = Int(read % Int64(Self.capacity))
        return (slot, metadata[slot])
    }
    func samples(at index: Int) -> UnsafePointer<Float> { UnsafePointer(storage + index * Self.maxFrames * 2) }
    func pop() { _ = OSAtomicIncrement64Barrier(counters + 1) }
}
