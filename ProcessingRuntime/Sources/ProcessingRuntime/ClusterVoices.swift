import Accelerate
import FluidAudio
import Foundation
import ProcessKit
import VoiceBank

enum ClusterVoices {
    private static let rate = 16_000.0
    private static let minimumSpeech = 5.0
    private static let minimumRMS: Float = 0.005623 // −45 dBFS

    struct Cluster {
        let engineID: String
        let speaker: TranscriptSpeaker
    }

    private struct Candidate {
        let span: SpeechInterval
        let clean: [SpeechInterval]
        let duration: Double
        let vector: [Float]
    }

    static func select(clusters: [Cluster], chunks: [ChunkEmbedding], audio: [Float],
                       report: RunControl) throws -> [VoiceEmbedding] {
        let bySpeaker = Dictionary(grouping: chunks, by: \.speakerId)
        let bounds = Double(audio.count) / rate
        var output: [VoiceEmbedding] = []
        for cluster in clusters {
            try report.check()
            let otherSpeech = TranscriptBuilder.merge(clusters.filter { $0.engineID != cluster.engineID }
                .flatMap { $0.speaker.intervals })
            let candidates = bySpeaker[cluster.engineID, default: []].compactMap { chunk -> Candidate? in
                let start = max(0, Double(chunk.startTimeSeconds)), end = min(bounds, Double(chunk.endTimeSeconds))
                guard start.isFinite, end.isFinite, end - start >= minimumSpeech,
                      chunk.embedding256.count == 256 else { return nil }
                let span = SpeechInterval(start, end)
                let clean = clipped(cluster.speaker.intervals, to: span)
                let duration = clean.reduce(0) { $0 + $1.endSec - $1.startSec }
                guard duration >= minimumSpeech, duration >= 0.75 * (end - start),
                      clean.allSatisfy({
                          TranscriptBuilder.voiced(otherSpeech, inside: $0) == 0 && rms(audio, interval: $0) >= minimumRMS
                      }) else { return nil }
                return Candidate(span: span, clean: clean, duration: duration, vector: chunk.embedding256)
            }.sorted { (-$0.duration, $0.span.startSec) < (-$1.duration, $1.span.startSec) }

            var chosen: [Candidate] = []
            for candidate in candidates {
                guard !chosen.contains(where: {
                    $0.span.startSec < candidate.span.endSec && candidate.span.startSec < $0.span.endSec
                }) else { continue }
                chosen.append(candidate)
                if chosen.count == 3 { break }
            }
            guard let vector = VoiceEmbedding.centroid(chosen.map(\.vector)) else { continue }
            let intervals = TranscriptBuilder.merge(chosen.flatMap(\.clean))
                .map { VoiceInterval(start: $0.startSec, end: $0.endSec) }
            let embedding = VoiceEmbedding(speakerId: cluster.speaker.id,
                cleanSeconds: intervals.reduce(0) { $0 + $1.duration }, intervals: intervals, vector: vector)
            if embedding.isUsable { output.append(embedding) }
        }
        return output
    }

    static func fallbackSpans(clusters: [Cluster], excluding embeddings: [VoiceEmbedding],
                              audio: [Float]) -> [(id: String, interval: SpeechInterval)] {
        let embedded = Set(embeddings.map(\.speakerId))
        let bounds = SpeechInterval(0, Double(audio.count) / rate)
        var fallback: [(String, SpeechInterval)] = []
        for cluster in clusters where !embedded.contains(cluster.speaker.id) {
            let others = TranscriptBuilder.merge(clusters.filter { $0.engineID != cluster.engineID }
                .flatMap { $0.speaker.intervals })
            let clean = clipped(cluster.speaker.intervals, to: bounds).flatMap {
                exclusiveParts(of: $0, excluding: others)
            }.filter { $0.endSec - $0.startSec >= minimumSpeech }
            for interval in clean.sorted(by: { $0.endSec - $0.startSec > $1.endSec - $1.startSec }) {
                let length = min(10, interval.endSec - interval.startSec)
                let middle = (interval.startSec + interval.endSec) / 2
                let span = SpeechInterval(middle - length / 2, middle + length / 2)
                if rms(audio, interval: span) >= minimumRMS {
                    fallback.append((cluster.speaker.id, span))
                    break
                }
            }
            if fallback.count == 8 { break }
        }
        return fallback
    }

    private static func clipped(_ intervals: [SpeechInterval], to span: SpeechInterval) -> [SpeechInterval] {
        var lower = 0, upper = intervals.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if intervals[middle].endSec <= span.startSec { lower = middle + 1 } else { upper = middle }
        }
        return intervals[lower...].prefix { $0.startSec < span.endSec }.map {
            SpeechInterval(max(span.startSec, $0.startSec), min(span.endSec, $0.endSec))
        }
    }

    private static func exclusiveParts(of span: SpeechInterval, excluding other: [SpeechInterval]) -> [SpeechInterval] {
        var next = span.startSec
        var parts: [SpeechInterval] = []
        for excluded in clipped(other, to: span) {
            if next < excluded.startSec { parts.append(SpeechInterval(next, excluded.startSec)) }
            next = excluded.endSec
        }
        if next < span.endSec { parts.append(SpeechInterval(next, span.endSec)) }
        return parts
    }

    private static func rms(_ audio: [Float], interval: SpeechInterval) -> Float {
        audio.withUnsafeBufferPointer { samples in
            guard let base = samples.baseAddress else { return 0 }
            let start = min(samples.count, Int(interval.startSec * rate))
            let end = min(samples.count, Int(interval.endSec * rate))
            guard end > start else { return 0 }
            var rms: Float = 0
            vDSP_rmsqv(base.advanced(by: start), 1, &rms, vDSP_Length(end - start))
            return rms
        }
    }
}
