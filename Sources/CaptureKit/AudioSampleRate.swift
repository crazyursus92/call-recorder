import CoreAudio
import Foundation

// Подменяемый доступ только к частоте; тесты не открывают устройства HAL.
struct AggregateRateAPI {
    var supported: () throws -> [AudioValueRange]
    var set: (Double) throws -> Void
    var read: () throws -> Double
}

enum AggregateSampleRate {
    static func valid(_ rate: Double) -> Bool { rate.isFinite && (8_000...192_000).contains(rate) }

    static func candidates(preferred: Double = 48_000, ranges: [AudioValueRange], fallback: Double) -> [Double] {
        // Сначала явно просим 48 кГц: aggregate с drift compensation может делать SRC сам.
        let nearest = ranges.compactMap { range -> Double? in
            guard range.mMinimum.isFinite, range.mMaximum.isFinite, range.mMinimum <= range.mMaximum else { return nil }
            let lower = max(8_000, range.mMinimum), upper = min(192_000, range.mMaximum)
            return lower <= upper ? min(upper, max(lower, preferred)) : nil
        }.sorted { abs($0 - preferred) < abs($1 - preferred) }
        var result: [Double] = []
        for value in [preferred] + nearest + [fallback] where valid(value) {
            if !result.contains(value) { result.append(value) }
        }
        return result
    }

    static func configure(fallback: Double, api: AggregateRateAPI, trace: CaptureTrace) throws -> Double {
        let ranges = (try? api.supported()) ?? []
        var failure: Error = CaptureError.invalid("Нет поддерживаемой частоты aggregate")
        for requested in candidates(ranges: ranges, fallback: fallback) {
            do {
                try api.set(requested)
                let actual = try api.read()
                guard valid(actual) else { throw CaptureError.invalid("Некорректная фактическая частота aggregate: \(actual)") }
                trace.record("Частота aggregate: requested=\(requested), readback=\(actual), AAC=48000")
                // HAL вправе округлить значение; дальше используется только прочитанная частота.
                return actual
            } catch {
                failure = error
                trace.record("Частота aggregate \(requested) недоступна: \(error.localizedDescription)")
            }
        }
        throw failure
    }
}

// Последнее подтверждённое состояние железа; sample_rate файла остаётся частотой AAC (48 кГц).
struct HardwareAudioFormat: Codable, Equatable {
    var inputDevice: UInt32
    var outputDevice: UInt32
    var micRate: Double
    var tapRate: Double
    var aggregateRate: Double
    var micChannels: Int
    var tapChannels: Int
}

struct AudioFormatMonitor {
    let baseline: HardwareAudioFormat
    var read: () throws -> HardwareAudioFormat
    func changed() -> Bool {
        guard let current = try? read() else { return true }
        return current != baseline
    }
}

// Оценка по аппаратным timestamp, а не времени выполнения IOProc. Только скаляры, без аллокаций.
struct AudioFrameClock {
    private var previousTime: UInt64 = 0
    private var previousFrames = 0
    private var intervalRate = 0.0
    private var seconds = 0.0
    private var frames = 0
    private var intervals = 0

    mutating func observe(frames currentFrames: Int, hostTime: UInt64, ticksPerSecond: Double) -> Double? {
        defer { previousTime = hostTime; previousFrames = currentFrames }
        guard currentFrames > 0, previousFrames > 0, hostTime > previousTime, previousTime > 0 else { return nil }
        let delta = Double(hostTime - previousTime) / ticksPerSecond
        let rate = Double(previousFrames) / delta
        guard delta < 0.2, AggregateSampleRate.valid(rate) else {
            seconds = 0; frames = 0; intervals = 0; intervalRate = 0
            return nil
        }
        // Окно через границу 48→16 кГц не должно превратиться в фиктивные 32 кГц.
        if intervalRate == 0 || abs(rate / intervalRate - 1) > 0.02 {
            seconds = 0; frames = 0; intervals = 0
        }
        intervalRate = rate
        seconds += delta; frames += previousFrames; intervals += 1
        guard intervals >= 8, seconds >= 0.25 else { return nil }
        let measured = Double(frames) / seconds
        seconds = 0; frames = 0; intervals = 0
        return measured
    }
}

func availableSampleRates(_ device: AudioDeviceID) throws -> [AudioValueRange] {
    var address = propertyAddress(kAudioDevicePropertyAvailableNominalSampleRates)
    var size: UInt32 = 0
    try checkAudio(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size), "Размер списка частот")
    let stride = MemoryLayout<AudioValueRange>.stride
    guard size > 0, size % UInt32(stride) == 0, size <= 65_536 else { return [] }
    var values = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / stride)
    try values.withUnsafeMutableBytes {
        try checkAudio(AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0.baseAddress!), "Список частот")
    }
    return Array(values.prefix(Int(size) / stride))
}
