import AVFoundation
import CoreAudio
import XCTest
@testable import CaptureKit

final class CaptureLifecycleTests: XCTestCase {
    func testAggregateStartsWithoutWaitingForTappedAudio() throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("Process taps требуют macOS 14.2") }
        let specification = AudioHardwareGraph.aggregateSpecification(inputUID: "test-mic" as CFString, tapUID: "test-tap")
        // Проверяем тот же словарь и мост в CFDictionary, которые получает Core Audio, без HAL.
        let bridged = specification as CFDictionary as NSDictionary
        let autoStart = try XCTUnwrap(bridged[kAudioAggregateDeviceTapAutoStartKey] as? NSNumber)
        XCTAssertFalse(autoStart.boolValue, "IO должен идти и при отсутствии воспроизведения у tapped-процессов")
        XCTAssertEqual(autoStart.intValue, 0)
        XCTAssertEqual(CFGetTypeID(autoStart), CFNumberGetTypeID(), "AudioHardware.h требует CFNumber")
        XCTAssertEqual(bridged[kAudioAggregateDeviceIsPrivateKey] as? Bool, true)
    }

    func testListenerRejectionIsNonfatalAndOtherSubscriptionsContinue() {
        var added: [AudioObjectID] = []
        var removed: [AudioObjectID] = []
        var delivered: AudioObjectPropertyListenerBlock?
        var value = "48000"
        var changes = 0
        let trace = CaptureTrace()
        let api = AudioListenerAPI(hasProperty: { object, _ in object != 99 }, add: { object, _, _, block in
            added.append(object)
            if object == 12 { return kAudioHardwareBadObjectError }
            delivered = block
            return noErr
        }, remove: { object, _, _, _ in removed.append(object); return noErr })
        let listeners = AudioPropertyListeners(queue: .main, trace: trace, api: api)
        var address = propertyAddress(kAudioDevicePropertyNominalSampleRate)
        for object: AudioObjectID in [99, 12, 42] {
            XCTAssertEqual(listeners.add(object: object, address: address,
                label: "test name=USB class='adev'", value: { value }, changed: { changes += 1 }), object == 42)
        }
        XCTAssertEqual(added, [12, 42]) // HasProperty=false не вызывает регистрацию.
        XCTAssertTrue(trace.messages.contains { $0.contains("!obj") && $0.contains("object=12") && $0.contains("selector='nsrt'") && $0.contains("name=USB") && $0.contains("class='adev'") })
        delivered?(1, &address)
        XCTAssertEqual(changes, 0) // HAL вправе уведомить без изменения значения.
        value = "44100"
        delivered?(1, &address)
        XCTAssertEqual(changes, 1)
        listeners.stop()
        value = "48000"
        delivered?(1, &address)
        XCTAssertEqual(changes, 1) // Отложенный callback уничтоженного графа не пересобирает новый.
        XCTAssertEqual(removed, [42])
    }

    func testWatchdogRequiresFirstFramesWithinFiveSeconds() {
        var watchdog = CaptureWatchdog()
        watchdog.start(at: 100, frames: 0)
        watchdog.graphReady(at: 101, baseline: 0)
        XCTAssertNil(watchdog.check(at: 105.999, frames: 0))
        XCTAssertEqual(watchdog.check(at: 106, frames: 0), .noFrames)
    }

    func testWatchdogAcceptsSilentFramesButDetectsLaterStall() {
        let ring = AudioRing()
        var samples = [Float](repeating: 0, count: 512 * 3)
        samples.withUnsafeMutableBytes { raw in
            var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 3,
                mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            ring.push(&input, micChannels: 1, rate: 48_000, generation: 1, hostTime: 0)
        }
        XCTAssertEqual(ring.receivedInputFrames, 512)
        XCTAssertEqual(ring.callbackCount, 1)
        var watchdog = CaptureWatchdog()
        watchdog.start(at: 0, frames: 0)
        XCTAssertNil(watchdog.check(at: 4, frames: ring.receivedInputFrames))
        XCTAssertNil(watchdog.check(at: 8.999, frames: ring.receivedInputFrames))
        XCTAssertEqual(watchdog.check(at: 9, frames: ring.receivedInputFrames), .noFrames)
    }

    func testWatchdogBoundsRepeatedFailedAndSuccessfulRebuilds() {
        for rebuildSucceeds in [false, true] {
            var watchdog = CaptureWatchdog()
            watchdog.start(at: 0, frames: 0)
            XCTAssertNil(watchdog.check(at: 1, frames: 1024))
            watchdog.graphUnavailable(at: 2)
            for time in stride(from: 4.0, through: 30, by: 2) {
                watchdog.graphUnavailable(at: time)
                if rebuildSucceeds { watchdog.graphReady(at: time, baseline: 1024) }
                XCTAssertNil(watchdog.check(at: time, frames: 1024))
            }
            XCTAssertEqual(watchdog.check(at: 32, frames: 1024), .rebuilding)
        }
    }

    func testWatchdogRebuildGetsFiveSecondsAndProgressResetsRecoveryBudget() {
        var watchdog = CaptureWatchdog()
        watchdog.start(at: 0, frames: 0)
        XCTAssertNil(watchdog.check(at: 1, frames: 100))
        watchdog.graphUnavailable(at: 2)
        watchdog.graphReady(at: 20, baseline: 100)
        XCTAssertNil(watchdog.check(at: 24.9, frames: 100))
        XCTAssertNil(watchdog.check(at: 25, frames: 200))
        watchdog.graphUnavailable(at: 26)
        XCTAssertNil(watchdog.check(at: 55.999, frames: 200))
        XCTAssertEqual(watchdog.check(at: 56, frames: 200), .rebuilding)
    }

    func testDiagnosticArgumentsAndLevels() throws {
        XCTAssertEqual(try CaptureDiagnosticOptions(arguments: ["--diagnose", "/tmp/test"]).seconds, 8)
        XCTAssertEqual(try CaptureDiagnosticOptions(arguments: ["--diagnose", "/tmp/test", "--seconds", "0.5"]).seconds, 0.5)
        for tail in ["0", "-1", "nan", "inf", "no"] {
            XCTAssertThrowsError(try CaptureDiagnosticOptions(arguments: ["--diagnose", "/tmp/test", "--seconds", tail]))
        }
        XCTAssertThrowsError(try CaptureDiagnosticOptions(arguments: ["--diagnose"]))
        var levels = AudioLevelSummary()
        XCTAssertEqual(levels.peakDBFS, -.infinity)
        try [Float(0.5), -0.5, 0.5, -0.5].withUnsafeBufferPointer { try levels.add($0) }
        XCTAssertEqual(levels.sampleCount, 4)
        XCTAssertEqual(levels.peakDBFS, -6.020599913, accuracy: 1e-8)
        XCTAssertEqual(levels.rmsDBFS, -6.020599913, accuracy: 1e-8)
        XCTAssertThrowsError(try [Float.nan].withUnsafeBufferPointer { try levels.add($0) })
    }

    func testDiagnosticReadsTrackInBoundedChunks() throws {
        guard let root = ProcessInfo.processInfo.environment["CALLRECORDER_HOME"], !root.isEmpty else {
            throw XCTSkip("Задайте временный CALLRECORDER_HOME")
        }
        let url = URL(fileURLWithPath: root).appendingPathComponent("\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 20_000)!
        buffer.frameLength = 20_000
        for index in 0..<20_000 { buffer.floatChannelData![0][index] = index % 2 == 0 ? 0.25 : -0.25 }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let track = try DiagnosticTrack.read(url)
        XCTAssertEqual(track.frames, 20_000)
        XCTAssertEqual(track.decodedFrames, 20_000)
        XCTAssertEqual(track.channels, 1)
        XCTAssertEqual(track.sampleRate, 48_000)
        XCTAssertEqual(track.levels.peakDBFS, -12.041199827, accuracy: 1e-8)
        XCTAssertEqual(track.levels.rmsDBFS, track.levels.peakDBFS, accuracy: 1e-8)
    }
}
