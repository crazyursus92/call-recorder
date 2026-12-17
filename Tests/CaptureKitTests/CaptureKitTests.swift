import AudioToolbox
import AVFoundation
import XCTest
@testable import CaptureKit

final class CaptureKitTests: XCTestCase {
    private var directory: URL!
    private var fixtureEncoder: String? { ProcessInfo.processInfo.environment["CAPTURE_TEST_FFMPEG"] }

    override func setUpWithError() throws {
        guard let root = ProcessInfo.processInfo.environment["CALLRECORDER_HOME"], !root.isEmpty else {
            throw XCTSkip("Задайте CALLRECORDER_HOME=$(mktemp -d) для изоляции данных")
        }
        directory = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if ProcessInfo.processInfo.environment["CAPTURE_KEEP_FIXTURES"] == "1" {
            if let directory { print("CAPTURE_FIXTURE=\(directory.path)") }
        } else if let directory { try FileManager.default.removeItem(at: directory) }
    }

    private func manifest(frames: Int64 = 0) -> CaptureManifest {
        CaptureManifest(status: "recording", startedAt: Date(timeIntervalSince1970: 1_798_123_456),
            endedAt: nil, sampleRate: 48_000, frames: frames)
    }

    @discardableResult
    private func sine(name: String, frames: Int, frequency: Double = 440) throws -> UInt32 {
        if let fixtureEncoder {
            _ = try run(fixtureEncoder, ["-v", "error", "-f", "lavfi", "-i", "sine=frequency=\(frequency):sample_rate=48000",
                "-af", "atrim=end_sample=\(frames),volume=2.4", "-c:a", "aac", "-b:a", "64000", "-f", "adts",
                directory.appendingPathComponent(name).path])
            return 1024 // Задержка нативного AAC-кодировщика FFmpeg в тестовом фикстуре.
        }
        let writer = try AACWriter(url: directory.appendingPathComponent(name), bitrate: 64_000)
        var buffer = [Float](repeating: 0, count: 1024)
        var offset = 0
        while offset < frames {
            let count = min(buffer.count, frames - offset)
            for i in 0..<count { buffer[i] = Float(sin(Double(i + offset) * frequency * 2 * .pi / 48_000) * 0.3) }
            try buffer.withUnsafeBufferPointer { try writer.write($0.baseAddress!, count: count) }
            offset += count
        }
        try writer.close()
        return writer.primingFrames
    }

    private func decoded(_ url: URL) throws -> (frames: Int64, samples: [Float]) {
        if let fixtureEncoder {
            let probe = URL(fileURLWithPath: fixtureEncoder).deletingLastPathComponent().appendingPathComponent("ffprobe").path
            let text = try run(probe, ["-v", "error", "-select_streams", "a:0", "-show_entries", "stream=duration_ts",
                "-of", "default=noprint_wrappers=1:nokey=1", url.path])
            let frames = try XCTUnwrap(Int64(String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
            let channels = try run(probe, ["-v", "error", "-select_streams", "a:0", "-show_entries", "stream=channels,sample_rate",
                "-of", "csv=p=0", url.path])
            XCTAssertEqual(String(decoding: channels, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), "48000,1")
            let raw = try run(fixtureEncoder, ["-v", "error", "-i", url.path, "-f", "f32le", "-c:a", "pcm_f32le", "pipe:1"])
            let samples = raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            return (frames, samples)
        }
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return (file.length, Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))))
    }

    func testManifestMatchesContractAndPublicResultInitializer() throws {
        try manifest(frames: 12345).save(in: directory)
        let data = try Data(contentsOf: directory.appendingPathComponent("capture.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), Set(["status", "started_at", "ended_at", "sample_rate", "frames"]))
        XCTAssertTrue(json["ended_at"] is NSNull)
        XCTAssertEqual(json["sample_rate"] as? Int, 48_000)
        XCTAssertTrue((json["started_at"] as? String)?.hasSuffix("Z") == true)
        XCTAssertEqual(try CaptureManifest.read(in: directory).frames, 12345)
        let result = manifest().result(in: directory)
        XCTAssertEqual(result, CaptureResult(directory: result.directory, micURL: result.micURL,
            systemURL: result.systemURL, startedAt: result.startedAt, endedAt: result.endedAt,
            durationSec: result.durationSec, sampleRate: result.sampleRate))
    }

    func testRemuxCopiesAACPacketsAndTrimsPriming() throws {
        let frames: Int64 = 144_123
        let prime = try sine(name: "source.aac", frames: Int(frames))
        let source = directory.appendingPathComponent("source.aac")
        let output = directory.appendingPathComponent("output.m4a")
        let packets = try ADTSRemuxer.packetCount(in: source)
        try ADTSRemuxer.remux(source: source, destination: output, packets: packets,
            validFrames: frames, primingFrames: prime)
        let audio = try decoded(output)
        XCTAssertEqual(audio.frames, frames)
        XCTAssertGreaterThan(audio.samples.map { abs($0) }.max() ?? 0, 0.2)
        XCTAssertEqual(try rawPackets(source), try rawPackets(output), "Ремукс не должен перекодировать AAC")
    }

    func testFinalizeTracksHaveEqualExactLength() throws {
        let prime = try sine(name: "mic.aac", frames: 96_123)
        try sine(name: "system.aac", frames: 96_123, frequency: 880)
        try EncodingInfo(primingFrames: prime).save(in: directory)
        try manifest().save(in: directory)
        let result = try CaptureRecovery.finalize(directory: directory, manifest: manifest(), exactFrames: 96_123)
        XCTAssertEqual(try decoded(result.micURL).frames, 96_123)
        XCTAssertEqual(try decoded(result.systemURL).frames, 96_123)
        let durations = try CaptureTrackDurations(micURL: result.micURL, systemURL: result.systemURL)
        XCTAssertEqual(durations.micFrames, 96_123)
        XCTAssertEqual(durations.systemFrames, 96_123)
        XCTAssertEqual(durations.differenceSeconds, 0)
        XCTAssertEqual(result.durationSec, Double(96_123) / 48_000, accuracy: 1e-9)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("mic.aac").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("system.aac").path))
        XCTAssertEqual(try CaptureManifest.read(in: directory).status, "finalized")
        XCTAssertEqual(try CaptureRecovery.recover(directory: directory).durationSec, result.durationSec)
    }

    func testStreamingADTSKeepsAACPayloadAndCanBeRemuxed() throws {
        let prime = try sine(name: "encoded.aac", frames: 96_123)
        let source = directory.appendingPathComponent("encoded.aac")
        let target = directory.appendingPathComponent("stream.aac")
        let writer = try StreamingADTSWriter(url: target)
        let bytes = try Data(contentsOf: source)
        var offset = 0
        while offset < bytes.count {
            let header = try ADTSHeader(bytes.subdata(in: offset..<min(bytes.count, offset + 9)))
            try bytes.withUnsafeBytes {
                try writer.write(packet: $0.baseAddress! + offset + header.headerBytes, count: header.frameBytes - header.headerBytes)
            }
            offset += header.frameBytes
        }
        try writer.close()
        try writer.close()
        XCTAssertEqual(try rawPackets(source), try rawPackets(target))
        let output = directory.appendingPathComponent("stream.m4a")
        try ADTSRemuxer.remux(source: target, destination: output, packets: ADTSRemuxer.packetCount(in: target),
                             validFrames: 96_123, primingFrames: prime)
        XCTAssertEqual(try decoded(output).frames, 96_123)
        XCTAssertGreaterThan(try decoded(output).samples.map { abs($0) }.max() ?? 0, 0.2)
    }

    func testStreamingADTSLengthBoundariesAndExistingFileProtection() throws {
        let url = directory.appendingPathComponent("bounds.aac")
        let writer = try StreamingADTSWriter(url: url)
        let sizes = [1, 2, 127, 255, 256, 1023, 2048, StreamingADTSWriter.maximumPacketBytes]
        let payload = Data(repeating: 0x5a, count: StreamingADTSWriter.maximumPacketBytes + 1)
        try payload.withUnsafeBytes { raw in
            XCTAssertThrowsError(try writer.write(packet: raw.baseAddress!, count: 0))
            XCTAssertThrowsError(try writer.write(packet: raw.baseAddress!, count: payload.count))
            for count in sizes { try writer.write(packet: raw.baseAddress!, count: count) }
        }
        try writer.close()
        XCTAssertThrowsError(try StreamingADTSWriter(url: url))
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, sizes.reduce(0, +) + 7 * sizes.count)
        var offset = 0
        for size in sizes {
            let header = try ADTSHeader(data.subdata(in: offset..<(offset + 7)))
            XCTAssertEqual(header.frameBytes, size + 7)
            XCTAssertEqual(header.headerBytes, 7)
            XCTAssertEqual(data.subdata(in: (offset + 7)..<(offset + 7 + size)), payload.prefix(size))
            offset += header.frameBytes
        }
        XCTAssertEqual(try ADTSRemuxer.packetCount(in: url), Int64(sizes.count))
        try payload.withUnsafeBytes { raw in
            XCTAssertThrowsError(try writer.write(packet: raw.baseAddress!, count: 1))
        }
    }

    func testRecoveryDropsTruncatedPacketAndUsesDiskInsteadOfStaleFrames() throws {
        let prime = try sine(name: "mic.aac", frames: 96_000)
        try sine(name: "system.aac", frames: 86_000, frequency: 880)
        try EncodingInfo(primingFrames: prime).save(in: directory)
        try manifest(frames: 123).save(in: directory)
        let system = directory.appendingPathComponent("system.aac")
        let bytes = try Data(contentsOf: system)
        try bytes.dropLast(13).write(to: system)
        let packets = try ADTSRemuxer.packetCount(in: system)
        let expected = packets * 1024 - Int64(prime)
        let result = try CaptureRecovery.recover(directory: directory)
        XCTAssertEqual(try decoded(result.micURL).frames, expected)
        XCTAssertEqual(try decoded(result.systemURL).frames, expected)
        XCTAssertEqual(result.endedAt.timeIntervalSince(result.startedAt), Double(expected) / 48_000, accuracy: 1e-6)
        XCTAssertEqual(try CaptureManifest.read(in: directory).frames, expected)
    }

    func testRecoveryCanRetryAfterOnlyFirstM4AWasPublished() throws {
        let prime = try sine(name: "mic.aac", frames: 48_000)
        try sine(name: "system.aac", frames: 48_000)
        try EncodingInfo(primingFrames: prime).save(in: directory)
        try manifest().save(in: directory)
        try Data("interrupted finalization".utf8).write(to: directory.appendingPathComponent("mic.m4a"))
        let result = try CaptureRecovery.recover(directory: directory)
        XCTAssertGreaterThan(try decoded(result.micURL).frames, 0)
        XCTAssertEqual(try decoded(result.micURL).frames, try decoded(result.systemURL).frames)
    }

    func testEmptyOrCorruptRecordingKeepsSourcesForInspection() throws {
        try manifest().save(in: directory)
        try Data([0xff, 0xf1]).write(to: directory.appendingPathComponent("mic.aac"))
        try Data([0xff, 0xf1]).write(to: directory.appendingPathComponent("system.aac"))
        XCTAssertThrowsError(try CaptureRecovery.recover(directory: directory))
        XCTAssertEqual(try CaptureManifest.read(in: directory).status, "recording")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("mic.aac").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".recovery-failed.json").path))
        XCTAssertFalse(CaptureRecovery.unfinished(in: directory.deletingLastPathComponent()).contains { $0.lastPathComponent == directory.lastPathComponent })
        XCTAssertThrowsError(try ADTSHeader(Data(repeating: 0, count: 7)))
    }

    func testUnfinishedIgnoresFinalizedMalformedAndSymlinkDirectories() throws {
        let active = directory.appendingPathComponent("active")
        let complete = directory.appendingPathComponent("complete")
        for path in [active, complete] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        try manifest().save(in: active)
        var final = manifest()
        final.status = "finalized"
        try final.save(in: complete)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: active)
        XCTAssertEqual(CaptureRecovery.unfinished(in: directory).map { $0.resolvingSymlinksInPath().path },
            [active.resolvingSymlinksInPath().path])
    }

    func testDownmixSeparatesTracksAndUsesFirstMicrophoneChannel() throws {
        let ring = AudioRing()
        var samples: [Float] = [1, 0.2, 0.4, -1, 0.6, 0.8]
        samples.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 3,
                mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            ring.push(&list, micChannels: 1, rate: 48_000, generation: 1, hostTime: 0)
            ring.flushProducer()
            let first = ring.front()!
            let data = ring.samples(at: first.index)
            XCTAssertEqual(data[0], 1)
            XCTAssertEqual(data[1], 0.3, accuracy: 1e-6)
            XCTAssertEqual(data[2], -1)
            XCTAssertEqual(data[3], 0.7, accuracy: 1e-6)
            ring.pop()
        }
        var multi: [Float] = [0.8, 0, 0, 0, 0, 0, 0, 0, 0.2, 0.4]
        multi.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 10,
                mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            ring.push(&list, micChannels: 8, rate: 48_000, generation: 1, hostTime: 0)
        }
        ring.flushProducer()
        let next = try XCTUnwrap(ring.front())
        XCTAssertEqual(ring.samples(at: next.index)[0], 0.8, accuracy: 1e-6)
        XCTAssertEqual(ring.samples(at: next.index)[1], 0.3, accuracy: 1e-6)
        XCTAssertEqual(ring.error, 0)
    }

    func testTwoSecondsOfFrameCapacityForTinyAndOversizedCallbacks() throws {
        for size in [1, 128, 8192, 16384] {
            let ring = AudioRing()
            fill(ring, frames: 384_000, ioFrames: size, rate: 192_000)
            ring.flushProducer()
            XCTAssertEqual(ring.droppedInputFrames, 0, "IO frames: \(size)")
            var frames = 0
            while let slot = ring.front() { frames += slot.metadata.frames; ring.pop() }
            XCTAssertEqual(frames, 384_000)
            XCTAssertEqual(ring.error, 0)
        }
    }

    func testOverflowIsReplacedInOrderAndTrailingLossIsRetained() throws {
        let ring = AudioRing()
        fill(ring, frames: AudioRing.frameCapacity + 1024, ioFrames: 16384)
        XCTAssertEqual(ring.error, 0)
        XCTAssertEqual(ring.droppedInputFrames, 1024)
        XCTAssertEqual(ring.lostOutputFrames, 1024)
        var timeline = CaptureTimeline()
        var samples = 0
        while let slot = ring.front() {
            XCTAssertEqual(timeline.advance(slot.metadata, ticksPerSecond: 1000), 0)
            samples += slot.metadata.frames
            ring.pop()
        }
        XCTAssertEqual(samples, AudioRing.frameCapacity)
        // Если запись остановлена до следующего успешного блока, хвост всё равно не теряется.
        var ending = timeline
        XCTAssertEqual(ending.finish(totalLoss: ring.lostOutputFrames, untilHostTime: nil), 1024)
        fill(ring, frames: 512, ioFrames: 128)
        let next = try XCTUnwrap(ring.front())
        XCTAssertEqual(timeline.advance(next.metadata, ticksPerSecond: 1000), 1024)
        XCTAssertEqual(timeline.finish(totalLoss: ring.lostOutputFrames, untilHostTime: nil), 0)
        let highRate = AudioRing()
        fill(highRate, frames: AudioRing.frameCapacity + 512, ioFrames: 8192, rate: 192_000)
        XCTAssertEqual(highRate.lostOutputFrames, 128)
    }

    func testTimelineFillsDeviceAndSameGenerationGapsWithoutDoubleCounting() {
        var timeline = CaptureTimeline()
        XCTAssertEqual(timeline.advance(.init(frames: 480, rate: 48_000, generation: 1, hostTime: 1000), ticksPerSecond: 1000), 0)
        XCTAssertEqual(timeline.advance(.init(frames: 480, rate: 48_000, generation: 1, hostTime: 1040, lostFramesBefore: 960), ticksPerSecond: 1000), 1440)
        XCTAssertEqual(timeline.advance(.init(frames: 480, rate: 48_000, generation: 2, hostTime: 1100, lostFramesBefore: 960), ticksPerSecond: 1000), 2400)
        XCTAssertEqual(timeline.finish(totalLoss: 960, untilHostTime: 1.21), 4800)
    }

    func testGraphRetryBackoffHasNoAttemptLimitAndResets() {
        var schedule = GraphRetrySchedule()
        XCTAssertEqual(schedule.nextDelay(), 0.25)
        XCTAssertEqual(schedule.nextDelay(), 1)
        for _ in 0..<10_000 { XCTAssertEqual(schedule.nextDelay(), 2) }
        schedule.reset()
        XCTAssertEqual(schedule.nextDelay(), 0.25)
    }

    private func fill(_ ring: AudioRing, frames: Int, ioFrames: Int, rate: Double = 48_000) {
        var buffer = [Float](repeating: 0.25, count: ioFrames * 3)
        buffer.withUnsafeMutableBytes { raw in
            var remaining = frames
            while remaining > 0 {
                let count = min(remaining, ioFrames)
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 3,
                    mDataByteSize: UInt32(count * 3 * 4), mData: raw.baseAddress))
                ring.push(&list, micChannels: 1, rate: rate, generation: 1, hostTime: 0)
                remaining -= count
            }
        }
    }

    func testNativeOverflowWritesEqualSilenceToBothFiles() throws {
        if fixtureEncoder != nil { throw XCTSkip("Нужен системный AAC-кодировщик для проверки PCM → AAC") }
        let ring = AudioRing()
        let writer = try PairedAudioWriter(directory: directory, config: .init(), ring: ring)
        fill(ring, frames: AudioRing.frameCapacity + 2048, ioFrames: 16384)
        let frames = try writer.finish()
        XCTAssertEqual(frames, Int64(AudioRing.frameCapacity + 2048))
        let result = try CaptureRecovery.finalize(directory: directory, manifest: manifest(), exactFrames: frames)
        for url in [result.micURL, result.systemURL] {
            let audio = try decoded(url)
            XCTAssertEqual(audio.frames, frames)
            XCTAssertLessThan(audio.samples.suffix(512).reduce(0.0) { $0 + Double(abs($1)) } / 512, 0.02)
        }
    }

    func testRecoveryAcceptsThousandPacketsFollowedByZerosOrGarbage() throws {
        let prime = try sine(name: "seed.aac", frames: 1_024_000)
        let seed = try Data(contentsOf: directory.appendingPathComponent("seed.aac"))
        var offset = 0
        for _ in 0..<1000 {
            offset += try ADTSHeader(Data(seed[offset..<offset + 7])).frameBytes
        }
        for (index, tail) in [Data(repeating: 0, count: 4096), Data(repeating: 0x37, count: 4096)].enumerated() {
            let folder = directory.appendingPathComponent("tail-\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var data = Data(seed.prefix(offset))
            data.append(tail)
            for name in ["mic.aac", "system.aac"] { try data.write(to: folder.appendingPathComponent(name)) }
            try manifest().save(in: folder)
            try EncodingInfo(primingFrames: prime).save(in: folder)
            let result = try CaptureRecovery.recover(directory: folder)
            for url in [result.micURL, result.systemURL] {
                XCTAssertEqual(try decoded(url).frames, 1_024_000 - Int64(prime))
            }
        }
    }

    func testInvalidManifestAndUnsupportedADTSAreQuarantinedWithoutDeletingSources() throws {
        let broken = directory.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let original = Data("{broken".utf8)
        try original.write(to: broken.appendingPathComponent("capture.json"))
        XCTAssertEqual(CaptureRecovery.unfinished(in: directory).count, 1)
        XCTAssertThrowsError(try CaptureRecovery.recover(directory: broken))
        XCTAssertTrue(CaptureRecovery.unfinished(in: directory).isEmpty)
        XCTAssertEqual(try Data(contentsOf: broken.appendingPathComponent("capture.json")), original)

        try sine(name: "mic.aac", frames: 48_000)
        var bytes = try Data(contentsOf: directory.appendingPathComponent("mic.aac"))
        bytes[2] = bytes[2] & 0xc3 | (4 << 2) // Валидный ADTS, но 44,1 кГц.
        try bytes.write(to: directory.appendingPathComponent("system.aac"))
        try manifest().save(in: directory)
        XCTAssertThrowsError(try CaptureRecovery.recover(directory: directory))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("system.aac")), bytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".recovery-failed.json").path))
    }

    func testRepeatedFinalizedRecoveryCleansLeftoversAndEditPrecedesMedia() throws {
        let prime = try sine(name: "mic.aac", frames: 48_000)
        try sine(name: "system.aac", frames: 48_000)
        try EncodingInfo(primingFrames: prime).save(in: directory)
        try manifest().save(in: directory)
        let result = try CaptureRecovery.recover(directory: directory)
        for name in ["mic.aac", "system.aac", "extra.aac", ".encoding.json", ".mic.finalizing.m4a", ".system.finalizing.m4a"] {
            try Data("leftover".utf8).write(to: directory.appendingPathComponent(name))
        }
        _ = try CaptureRecovery.recover(directory: directory)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(Set(remaining), Set(["capture.json", "mic.m4a", "system.m4a"]))
        let data = try Data(contentsOf: result.micURL)
        // Последний moov — опубликованный; исходный блок помечен free.
        let movie = try XCTUnwrap(data.range(of: Data("moov".utf8), options: .backwards))
        let valid = data[movie.lowerBound...]
        let track = try XCTUnwrap(valid.range(of: Data("tkhd".utf8)))
        let edit = try XCTUnwrap(valid.range(of: Data("edts".utf8)))
        let media = try XCTUnwrap(valid.range(of: Data("mdia".utf8)))
        XCTAssertLessThan(track.lowerBound, edit.lowerBound)
        XCTAssertLessThan(edit.lowerBound, media.lowerBound)
        XCTAssertEqual(try decoded(result.micURL).frames, try decoded(result.systemURL).frames)
    }

    func testRateChangesKeepSameFilesAndEqualLengths() throws {
        if fixtureEncoder != nil {
            throw XCTSkip("Этот тест требует системный AAC-кодировщик; FFmpeg проверяет только ремукс и восстановление")
        }
        let ring = AudioRing()
        let writer = try PairedAudioWriter(directory: directory, config: .init(), ring: ring)
        writer.start()
        for (index, rate) in [48_000.0, 24_000, 44_100, 48_000].enumerated() {
            let count = Int(rate / 10)
            var samples = [Float](repeating: 0, count: count * 3)
            for i in 0..<count {
                let value = Float(sin(Double(i) * 440 * 2 * .pi / rate) * 0.3)
                samples[i * 3] = value
                samples[i * 3 + 1] = -value
                samples[i * 3 + 2] = -value
            }
            samples.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 3,
                    mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                ring.push(&list, micChannels: 1, rate: rate, generation: UInt64(index), hostTime: 0)
            }
        }
        let frames = try writer.finish()
        XCTAssertEqual(frames, 19_200, accuracy: 2)
        let result = try CaptureRecovery.finalize(directory: directory, manifest: manifest(), exactFrames: frames)
        let mic = try decoded(result.micURL)
        let system = try decoded(result.systemURL)
        XCTAssertEqual(mic.frames, frames)
        XCTAssertEqual(system.frames, frames)
        let correlation = zip(mic.samples, system.samples).reduce(0.0) { $0 + Double($1.0 * $1.1) }
        XCTAssertLessThan(correlation, -100, "Обе дорожки должны содержать сигнал, а не только одинаковую длину")
    }

    private func rawPackets(_ url: URL) throws -> [Data] {
        if let fixtureEncoder {
            let data: Data
            if url.pathExtension == "aac" { data = try Data(contentsOf: url) }
            else { data = try run(fixtureEncoder, ["-v", "error", "-i", url.path, "-map", "0:a", "-c:a", "copy", "-f", "adts", "pipe:1"]) }
            var packets: [Data] = []
            var offset = 0
            while offset + 7 <= data.count {
                let header = try ADTSHeader(Data(data[offset..<offset + 7]))
                guard offset + header.frameBytes <= data.count else { break }
                packets.append(Data(data[offset + header.headerBytes..<offset + header.frameBytes]))
                offset += header.frameBytes
            }
            return packets
        }
        var file: AudioFileID?
        try checkAudio(AudioFileOpenURL(url as CFURL, .readPermission, 0, &file), "Открытие пакетов")
        let source = try XCTUnwrap(file)
        defer { AudioFileClose(source) }
        var size: UInt32 = 8
        var count: UInt64 = 0
        try checkAudio(AudioFileGetProperty(source, kAudioFilePropertyAudioDataPacketCount, &size, &count), "Число пакетов")
        var result: [Data] = []
        for index in 0..<count {
            var data = Data(count: 8192)
            var bytes = UInt32(data.count)
            var packets: UInt32 = 1
            var description = AudioStreamPacketDescription()
            try data.withUnsafeMutableBytes { raw in
                try checkAudio(AudioFileReadPacketData(source, false, &bytes, &description, Int64(index), &packets,
                    raw.baseAddress!), "Чтение пакета")
            }
            result.append(data.prefix(Int(bytes)))
        }
        return result
    }

    private func run(_ executable: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CaptureError.invalid("Тестовый инструмент завершился с кодом \(process.terminationStatus)") }
        return data
    }
}
