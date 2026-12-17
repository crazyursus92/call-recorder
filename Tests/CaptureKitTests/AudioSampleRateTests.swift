import AVFoundation
import CoreAudio
import XCTest
@testable import CaptureKit

final class AudioSampleRateTests: XCTestCase {
    func testAggregateDriftCompensatesMicAndTap() throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("Process taps требуют macOS 14.2") }
        let spec = AudioHardwareGraph.aggregateSpecification(inputUID: "mic" as CFString, tapUID: "tap")
        let mic = try XCTUnwrap((spec[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]])?.first)
        let tap = try XCTUnwrap((spec[kAudioAggregateDeviceTapListKey] as? [[String: Any]])?.first)
        XCTAssertEqual(spec[kAudioAggregateDeviceMainSubDeviceKey] as? String, "mic")
        XCTAssertEqual((mic[kAudioSubDeviceDriftCompensationKey] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(tap[kAudioSubTapDriftCompensationKey] as? Bool, true)
        XCTAssertEqual((spec[kAudioAggregateDeviceTapAutoStartKey] as? NSNumber)?.intValue, 0)
    }

    func testRateCandidatesPrefer48KThenNearestValidSupportedRange() {
        let ranges = [AudioValueRange(mMinimum: 16_000, mMaximum: 16_000),
                      AudioValueRange(mMinimum: 44_100, mMaximum: 44_100),
                      AudioValueRange(mMinimum: .nan, mMaximum: 48_000)]
        XCTAssertEqual(AggregateSampleRate.candidates(ranges: ranges, fallback: 24_000), [48_000, 44_100, 16_000, 24_000])
        XCTAssertEqual(AggregateSampleRate.candidates(ranges: [AudioValueRange(mMinimum: 8_000, mMaximum: 96_000)], fallback: 48_000), [48_000])
    }

    func testHFPDeviceCanReject48KAndUseActualReadback() throws {
        var requests: [Double] = []
        var actual = 16_000.0
        let api = AggregateRateAPI(supported: { [AudioValueRange(mMinimum: 16_000, mMaximum: 16_000)] }, set: {
            requests.append($0)
            if $0 == 48_000 { throw CaptureError.invalid("HFP") }
            actual = $0
        }, read: { actual })
        XCTAssertEqual(try AggregateSampleRate.configure(fallback: 16_000, api: api, trace: CaptureTrace()), 16_000)
        XCTAssertEqual(requests, [48_000, 16_000])
    }

    func testReadbackIsUsedEvenWhenHALClampsRequest() throws {
        var requested = 0.0
        let api = AggregateRateAPI(supported: { [] }, set: { requested = $0 }, read: { 24_000 })
        XCTAssertEqual(try AggregateSampleRate.configure(fallback: 16_000, api: api, trace: CaptureTrace()), 24_000)
        XCTAssertEqual(requested, 48_000)
        let invalid = AggregateRateAPI(supported: { [] }, set: { _ in }, read: { .nan })
        XCTAssertThrowsError(try AggregateSampleRate.configure(fallback: 16_000, api: invalid, trace: CaptureTrace()))
    }

    func testHardwareClockTracksHFPChangeWithoutInventingIntermediateRate() {
        var clock = AudioFrameClock()
        var time: UInt64 = 1_000_000_000
        var measured: [Double] = []
        for rate in [48_000.0, 16_000, 24_000, 48_000] {
            for _ in 0..<100 {
                if let value = clock.observe(frames: 480, hostTime: time, ticksPerSecond: 1e9) { measured.append(value) }
                time += UInt64((480 / rate * 1e9).rounded())
            }
        }
        for rate in [48_000.0, 16_000, 24_000] {
            XCTAssertTrue(measured.contains { abs($0 - rate) < 1 })
        }
        XCTAssertTrue(measured.allSatisfy { value in [48_000.0, 16_000, 24_000].contains { abs($0 - value) < 1 } })
        XCTAssertNil(clock.observe(frames: 480, hostTime: 0, ticksPerSecond: 1e9))
    }

    func testHardwareClockRejectsFlappingAndDeliveryGap() {
        var clock = AudioFrameClock()
        var time: UInt64 = 1_000_000_000
        for index in 0..<100 {
            XCTAssertNil(clock.observe(frames: 480, hostTime: time, ticksPerSecond: 1e9))
            time += index % 2 == 0 ? 10_000_000 : 30_000_000
        }
        XCTAssertNil(clock.observe(frames: 480, hostTime: time + 1_000_000_000, ticksPerSecond: 1e9))
    }

    private var format: HardwareAudioFormat {
        HardwareAudioFormat(inputDevice: 1, outputDevice: 2, micRate: 48_000, tapRate: 48_000,
                            aggregateRate: 48_000, micChannels: 1, tapChannels: 2)
    }

    func testSameDeviceChangingRateAndDisappearingOutputTriggerRebuild() {
        var current = format
        let monitor = AudioFormatMonitor(baseline: current, read: { current })
        XCTAssertFalse(monitor.changed())
        current.micRate = 16_000
        XCTAssertTrue(monitor.changed(), "Не нужен новый UID для смены HFP")
        current = format; current.tapRate = 24_000
        XCTAssertTrue(monitor.changed())
        current = format; current.outputDevice = 0
        XCTAssertTrue(monitor.changed())
        let withoutOutput = AudioFormatMonitor(baseline: current, read: { current })
        XCTAssertFalse(withoutOutput.changed(), "Само отсутствие output не должно запускать бесконечные пересборки")
        current.outputDevice = 3
        XCTAssertTrue(withoutOutput.changed())
        let unavailable = AudioFormatMonitor(baseline: format, read: { throw CaptureError.invalid("устройство исчезло") })
        XCTAssertTrue(unavailable.changed())
    }

    func testSilentMonoTapContinuesAndChannelChangeRequestsRebuild() throws {
        let ring = AudioRing()
        var zeros = [Float](repeating: 0, count: 512 * 2)
        var watchdog = CaptureWatchdog()
        watchdog.start(at: 0, frames: 0)
        for second in 1...60 {
            zeros.withUnsafeMutableBytes { raw in
                var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
                    mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                ring.push(&input, micChannels: 1, rate: 16_000, generation: 1, hostTime: 0, systemChannels: 1)
            }
            XCTAssertNil(watchdog.check(at: Double(second), frames: ring.receivedInputFrames))
            ring.pop()
        }
        XCTAssertEqual(ring.callbackCount, 60)
        XCTAssertEqual(ring.error, 0)
        zeros.withUnsafeMutableBytes { raw in
            var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
                mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            ring.push(&input, micChannels: 2, rate: 24_000, generation: 2, hostTime: 0)
        }
        XCTAssertEqual(ring.changedFormatGeneration, 2)
        XCTAssertEqual(ring.error, 0, "Изменение раскладки — пересборка, а не фатальная ошибка кодировщика")
    }

    func testSRCFromHFPDoesNotSpeedUpAndBothTracksStayAligned() throws {
        let converter = StereoPCMConverter()
        var left: [Float] = [], right: [Float] = []
        let emit: (AVAudioPCMBuffer) -> Void = { buffer in
            left.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            right.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![1], count: Int(buffer.frameLength)))
        }
        for rate in [48_000.0, 16_000, 24_000, 44_100, 48_000] {
            let frames = Int(rate / 5)
            var chunk = [Float](repeating: 0, count: AudioRing.maxFrames * 2)
            for offset in stride(from: 0, to: frames, by: AudioRing.maxFrames) {
                let count = min(AudioRing.maxFrames, frames - offset)
                for i in 0..<count {
                    chunk[i * 2] = Float(sin(Double(i + offset) * 400 * 2 * .pi / rate) * 0.3)
                    chunk[i * 2 + 1] = -chunk[i * 2]
                }
                try chunk.withUnsafeBufferPointer { try converter.consume($0.baseAddress!, frames: count, rate: rate, emit: emit) }
            }
            try converter.flush(emit: emit)
        }
        XCTAssertEqual(left.count, 48_000, accuracy: 4, "Секунда 48→16→24→44,1→48 кГц должна остаться секундой")
        XCTAssertEqual(left.count, right.count)
        let rising = zip(left, left.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
        XCTAssertEqual(rising, 400, accuracy: 5, "Тон 400 Гц не должен ускориться в 2/3 раза")
        XCTAssertLessThan(zip(left, right).map { abs($0 + $1) }.max() ?? 1, 0.00001)
    }

    func testHardwareRateMetadataDoesNotRelabelEncoded48KAudio() throws {
        guard let root = ProcessInfo.processInfo.environment["CALLRECORDER_HOME"] else { throw XCTSkip("Нужен временный CALLRECORDER_HOME") }
        let directory = URL(fileURLWithPath: root).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var hardware = format
        hardware.micRate = 16_000; hardware.aggregateRate = 16_000
        let manifest = CaptureManifest(status: "recording", startedAt: Date(), endedAt: nil,
            sampleRate: 48_000, frames: 48_000, hardwareFormat: hardware)
        try manifest.save(in: directory)
        let loaded = try CaptureManifest.read(in: directory)
        XCTAssertEqual(loaded.hardwareFormat, hardware)
        XCTAssertEqual(loaded.result(in: directory).sampleRate, 48_000)
        XCTAssertEqual(loaded.result(in: directory).durationSec, 1)
    }

    func testTrackDurationComparisonReadsBothFilesIndependently() throws {
        guard let root = ProcessInfo.processInfo.environment["CALLRECORDER_HOME"] else { throw XCTSkip("Нужен временный CALLRECORDER_HOME") }
        let directory = URL(fileURLWithPath: root).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mic = directory.appendingPathComponent("mic.caf"), system = directory.appendingPathComponent("system.caf")
        for (url, rate, frames) in [(mic, 16_000.0, 16_000), (system, 48_000.0, 47_952)] {
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
            buffer.frameLength = AVAudioFrameCount(frames)
            buffer.floatChannelData![0].update(repeating: 0, count: frames)
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let durations = try CaptureTrackDurations(micURL: mic, systemURL: system)
        XCTAssertEqual(durations.micFrames, 16_000)
        XCTAssertEqual(durations.systemFrames, 47_952)
        XCTAssertEqual(durations.differenceSeconds, 0.001, accuracy: 1e-10)
    }
}
