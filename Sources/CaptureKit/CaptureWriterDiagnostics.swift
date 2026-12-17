import CoreAudio
import Foundation

/// Ускоренный PCM → ring → SRC → два системных AAC → ADTS, без микрофона/HAL.
public enum CaptureWriterDiagnostics {
    public static func run(directory: URL, seconds: Double, progress: (Double) -> Void = { _ in }) throws -> CaptureResult {
        guard seconds.isFinite, seconds > 0, seconds <= 86_400 else {
            throw CaptureError.invalid("Синтетический прогон: --seconds от 0 до 86400")
        }
        let total = Int64((seconds * 48_000).rounded())
        guard total > 0 else { throw CaptureError.invalid("Нужен хотя бы один кадр") }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["capture.json", "mic.aac", "system.aac", "mic.m4a", "system.m4a", EncodingInfo.filename] {
            guard !fm.fileExists(atPath: directory.appendingPathComponent(name).path) else {
                throw CaptureError.invalid("Для прогона нужен пустой каталог")
            }
        }
        var manifest = CaptureManifest(status: "recording", startedAt: Date(), endedAt: nil, sampleRate: 48_000, frames: 0)
        try manifest.save(in: directory)
        let ring = AudioRing()
        let writer = try PairedAudioWriter(directory: directory, config: .init(), ring: ring)
        writer.start()
        defer { _ = try? writer.finish() }
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: AudioRing.maxFrames * 3)
        defer { samples.deallocate() }
        for frame in 0..<AudioRing.maxFrames {
            let value = Float(sin(Double(frame) * 375 * 2 * .pi / 48_000) * 0.25)
            samples[frame * 3] = value
            samples[frame * 3 + 1] = -value; samples[frame * 3 + 2] = -value
        }
        var produced: Int64 = 0
        var nextReport: Int64 = 60 * 48_000
        while produced < total {
            let boundary = min(total, min(nextReport, produced + 65_536))
            while produced < boundary {
                let count = Int(min(Int64(AudioRing.maxFrames), boundary - produced))
                var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 3,
                    mDataByteSize: UInt32(count * 3 * MemoryLayout<Float>.size), mData: samples))
                ring.push(&input, micChannels: 1, rate: 48_000, generation: 1, hostTime: 0)
                produced += Int64(count)
            }
            ring.flushProducer()
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            while true {
                let state = writer.snapshot
                if let error = state.error { throw error }
                if state.frames >= produced { break }
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw CaptureError.invalid("Writer не продвинулся за 30 с") }
                Thread.sleep(forTimeInterval: 0.001)
            }
            if produced >= nextReport || produced == total {
                try autoreleasepool {
                    manifest.frames = produced; try manifest.save(in: directory)
                    progress(Double(produced) / 48_000)
                }
                nextReport += 60 * 48_000
            }
        }
        let frames = try writer.finish()
        guard ring.lostOutputFrames == 0, frames == total else { throw CaptureError.invalid("Синтетический прогон потерял кадры") }
        manifest.frames = frames
        try manifest.save(in: directory)
        return try CaptureRecovery.finalize(directory: directory, manifest: manifest, exactFrames: frames)
    }
}
