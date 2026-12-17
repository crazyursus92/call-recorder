import AVFoundation

// Оба канала проходят один SRC: одинаковая фаза, задержка и число выходных кадров.
final class StereoPCMConverter {
    private var converter: AVAudioConverter?
    private var input: AVAudioPCMBuffer?
    private var output: AVAudioPCMBuffer?
    private var sourceRate: Double = 0

    func consume(_ samples: UnsafePointer<Float>, frames: Int, rate: Double,
                 emit: (AVAudioPCMBuffer) throws -> Void) throws {
        guard AggregateSampleRate.valid(rate), (1...AudioRing.maxFrames).contains(frames) else {
            throw CaptureError.invalid("Неверный размер/частота PCM для SRC")
        }
        if sourceRate != rate || input == nil {
            try flush(emit: emit)
            sourceRate = rate
            let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
            let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
            input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(AudioRing.maxFrames))
            output = AVAudioPCMBuffer(pcmFormat: target,
                frameCapacity: AVAudioFrameCount(ceil(Double(AudioRing.maxFrames) * 48_000 / rate) + 4096))
            if rate != 48_000 {
                converter = AVAudioConverter(from: source, to: target)
                guard converter != nil else { throw CaptureError.invalid("Не создан преобразователь частоты") }
            }
        }
        guard let input, let channels = input.floatChannelData else { throw CaptureError.invalid("Не создан PCM-буфер") }
        input.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            channels[0][i] = samples[2 * i]
            channels[1][i] = samples[2 * i + 1]
        }
        if converter == nil { try emit(input) }
        else { try convert(input, ending: false, emit: emit) }
    }

    func flush(emit: (AVAudioPCMBuffer) throws -> Void) throws {
        try convert(nil, ending: true, emit: emit)
        converter = nil; input = nil; output = nil; sourceRate = 0
    }

    private func convert(_ supplied: AVAudioPCMBuffer?, ending: Bool,
                         emit: (AVAudioPCMBuffer) throws -> Void) throws {
        guard let converter, let output else { return }
        var delivered = false
        while true {
            var error: NSError?
            output.frameLength = 0
            let status = converter.convert(to: output, error: &error) { _, state in
                if !delivered, let supplied {
                    delivered = true; state.pointee = .haveData
                    return supplied
                }
                state.pointee = ending ? .endOfStream : .noDataNow
                return nil
            }
            if let error { throw error }
            if status == .error { throw CaptureError.invalid("Ошибка преобразования частоты") }
            if output.frameLength > 0 { try emit(output) }
            if status != .haveData { break }
        }
    }
}
