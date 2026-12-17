import FluidAudio
import ProcessKit
import VoiceBank
import XCTest
@testable import ProcessingRuntime

final class ClusterVoicesTests: XCTestCase {
    private let report = RunControl(check: {}, progress: { _ in })
    private let vector = [Float(1)] + Array(repeating: Float(0), count: 255)

    func testUsesCachedVectorOnlyForLongLoudExclusiveSpeech() throws {
        let clusters = [
            cluster("S1", [(0, 7)]), cluster("S2", [(8, 15)]),
            cluster("S3", [(16, 20)]), cluster("S4", [(21, 28)]), cluster("S5", [(24, 28)]),
        ]
        let chunks = [
            chunk("S1", 0, 7), chunk("S2", 8, 15), chunk("S3", 16, 20), chunk("S4", 21, 28), chunk("S5", 24, 28),
        ]
        var audio = [Float](repeating: 0.1, count: 30 * 16_000)
        audio.replaceSubrange((8 * 16_000)..<(15 * 16_000), with: repeatElement(Float(0.0001), count: 7 * 16_000))
        let voices = try ClusterVoices.select(clusters: clusters, chunks: chunks, audio: audio, report: report)
        XCTAssertEqual(voices.map(\.speakerId), ["cluster-S1"])
        XCTAssertEqual(voices.first?.cleanSeconds, 7)
        XCTAssertEqual(voices.first?.vector, vector)
    }

    func testFallbackUsesOnlyExclusiveSpansAndSkipsExistingSamples() {
        let clusters = [cluster("S1", [(0, 15)]), cluster("S2", [(6, 9)]), cluster("S3", [(16, 22)])]
        let audio = [Float](repeating: 0.1, count: 24 * 16_000)
        let fallback = ClusterVoices.fallbackSpans(clusters: clusters, excluding: [], audio: audio)
        XCTAssertEqual(fallback.map(\.id), ["cluster-S1", "cluster-S3"])
        XCTAssertTrue(fallback[0].interval.endSec <= 6 || fallback[0].interval.startSec >= 9)
        XCTAssertTrue(fallback.allSatisfy { $0.interval.endSec - $0.interval.startSec >= 5 })
        let cached = VoiceEmbedding(speakerId: "cluster-S3", cleanSeconds: 6,
                                    intervals: [.init(start: 16, end: 22)], vector: vector)
        XCTAssertEqual(ClusterVoices.fallbackSpans(clusters: clusters, excluding: [cached], audio: audio).map(\.id),
                       ["cluster-S1"])
    }

    private func cluster(_ id: String, _ spans: [(Double, Double)]) -> ClusterVoices.Cluster {
        ClusterVoices.Cluster(engineID: id, speaker: TranscriptSpeaker(id: "cluster-" + id, track: .system,
            intervals: spans.map { SpeechInterval($0.0, $0.1) }))
    }

    private func chunk(_ id: String, _ start: Double, _ end: Double) -> ChunkEmbedding {
        ChunkEmbedding(speakerId: id, chunkIndex: 0, speakerIndex: 0, startTimeSeconds: start,
                       endTimeSeconds: end, embedding256: vector)
    }
}
