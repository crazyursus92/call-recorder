import AVFoundation

/// Длительности читаются из двух файлов независимо, без декодирования всей длинной записи.
public struct CaptureTrackDurations {
    public let micFrames: Int64
    public let systemFrames: Int64
    public let micSampleRate: Double
    public let systemSampleRate: Double
    public var micSeconds: Double { Double(micFrames) / micSampleRate }
    public var systemSeconds: Double { Double(systemFrames) / systemSampleRate }
    public var differenceSeconds: Double { micSeconds - systemSeconds }

    public init(micURL: URL, systemURL: URL) throws {
        let mic = try AVAudioFile(forReading: micURL)
        let system = try AVAudioFile(forReading: systemURL)
        micFrames = mic.length; systemFrames = system.length
        micSampleRate = mic.processingFormat.sampleRate; systemSampleRate = system.processingFormat.sampleRate
        guard micSampleRate > 0, systemSampleRate > 0 else { throw CaptureError.invalid("Некорректная частота дорожек") }
    }

    public var description: String {
        String(format: "Длительности файлов: mic=%.9f с (%lld кадров, %.0f Hz), system=%.9f с (%lld кадров, %.0f Hz); разница mic-system=%.9f с (%.6f мс)",
            micSeconds, micFrames, micSampleRate, systemSeconds, systemFrames, systemSampleRate,
            differenceSeconds, differenceSeconds * 1000)
    }
}
