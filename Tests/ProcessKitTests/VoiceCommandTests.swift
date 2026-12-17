import Foundation
import ProcessingLock
import VoiceBank
import XCTest
@testable import ProcessKit

final class VoiceCommandTests: XCTestCase {
    private let model = ModelVersion(engine: "FluidAudio", engineVersion: "0.18.7", id: .diarizer, revision: "fixed")
    private let track = SpeechInterval(2, 8)
    private let vector = [Float(1)] + Array(repeating: Float(0), count: 255)

    private func fixture(legacy: Bool) throws -> (root: URL, recording: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voices-pipeline-" + UUID().uuidString)
        let recording = root.appendingPathComponent("20261216-120000-ab12")
        let work = recording.appendingPathComponent(".processing")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let capture = #"{"status":"finalized","started_at":"2026-12-16T12:00:00Z","sample_rate":48000,"frames":480000}"#
        try Data(capture.utf8).write(to: recording.appendingPathComponent("capture.json"))
        for file in ["mic.m4a", "system.m4a"] { try Data([1]).write(to: recording.appendingPathComponent(file)) }
        let clusters = [TranscriptSpeaker(id: "speaker", track: .system, intervals: [track])]
        if legacy {
            try ProcessingJSON.write(clusters, to: work.appendingPathComponent("diarize.json"))
        } else {
            let embedding = VoiceEmbedding(speakerId: "speaker", cleanSeconds: 6,
                                            intervals: [.init(start: 2, end: 8)], vector: vector)
            try ProcessingJSON.writePrivate(DiarizationCheckpoint(clusters: clusters, model: model, embeddings: [embedding]),
                                            to: work.appendingPathComponent("diarize.json"))
        }
        try ProcessingJSON.write(TrackTranscript(language: "und", segments: [], speech: []),
                                 to: work.appendingPathComponent("transcribe-mic.json"))
        let sentence = TranscriptSegment(id: "text", start: 2, end: 8, track: .system, text: "Добрый день.")
        try ProcessingJSON.write(TrackTranscript(language: "ru", segments: [sentence], speech: [track]),
                                 to: work.appendingPathComponent("transcribe-system.json"))
        let screen = #"{"schema":1,"app":"app","samples":[{"t":2,"name":"Анна","conf":0.95,"how":"border","reason":""}]}"#
        try Data(screen.utf8).write(to: recording.appendingPathComponent("speakers.json"))
        var state = ProcessingState()
        for stage: ProcessingStage in [.transcribeMic, .transcribeSystem, .diarize] { state[stage].status = .succeeded }
        try ProcessingJSON.write(state, to: recording.appendingPathComponent("processing.json"))
        return (root, recording)
    }

    private func command(_ root: URL, _ object: [String: Any]) async throws -> (Int32, [String: Any]) {
        var request = object
        request["schema"] = 1
        let result = await VoiceCommand(root: root, ownerName: nil).run(try JSONSerialization.data(withJSONObject: request))
        return (result.code, try XCTUnwrap(try JSONSerialization.jsonObject(with: result.response) as? [String: Any]))
    }

    private func refresh(_ root: URL, _ recording: URL) async -> Int32 {
        await ProcessingCommand(emit: { _ in }).run(.init(
            arguments: ["--process", recording.path, "--from-stage", "identify"], root: root, ownerName: nil))
    }

    private func speaker(_ directory: URL) throws -> TranscriptSpeaker {
        try XCTUnwrap(ProcessingJSON.read(Transcript.self, from: directory.appendingPathComponent("transcript.json"))
            .speakers.first { $0.track == .system })
    }

    func testLegacyCheckpointAndDuplicateScreenConfirmationAreReadOnlyUntilChosen() async throws {
        let (root, recording) = try fixture(legacy: true)
        let fresh = await refresh(root, recording)
        XCTAssertEqual(fresh, 0)
        XCTAssertEqual(try speaker(recording).source, .screen)
        let bank = VoiceBank(root: root)
        let existing = try XCTUnwrap(bank.assign(recordingId: "past", speakerId: "old", intervals: [],
            selection: .name("Анна Светлова", createNew: false), embedding: nil, model: nil, origin: .manual))
        XCTAssertEqual(try bank.rename(personId: existing, name: "Анна Светлова", aliases: ["Анна"]), existing)
        let stateURL = recording.appendingPathComponent("processing.json")
        let bytes = try Data(contentsOf: stateURL)
        let base: [String: Any] = ["recording_dir": recording.path, "speaker_id": "speaker"]
        let inspected = try await command(root, base.merging(["op": "inspect"], uniquingKeysWith: { $1 }))
        let statuses = try XCTUnwrap((inspected.1["result"] as? [String: Any])?["speakers"] as? [[String: String]])
        XCTAssertEqual(statuses.first?["embedding_status"], "needs_diarization")
        for request: [String: Any] in [["op": "confirm"], ["op": "assign", "name": "  АННА "]] {
            let response = try await command(root, base.merging(request, uniquingKeysWith: { $1 }))
            XCTAssertEqual(response.0, 64)
            let error = try XCTUnwrap(response.1["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? String, "person_exists")
            XCTAssertEqual((error["candidates"] as? [[String: String]])?.first?["person_id"], existing)
        }
        XCTAssertEqual(try Data(contentsOf: stateURL), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.appendingPathComponent("speaker-overrides.json").path))
        let confirmed = try await command(root, base.merging(["op": "confirm", "create_new": true], uniquingKeysWith: { $1 }))
        XCTAssertEqual(confirmed.0, 0)
        let saved = try XCTUnwrap(confirmed.1["result"] as? [String: Any])
        XCTAssertEqual(saved["sample_saved"] as? Bool, false)
        XCTAssertEqual(try bank.list().count, 2)
        XCTAssertEqual(try speaker(recording).source, .manual)
        XCTAssertNotEqual(try speaker(recording).personId, existing)
        let assigned = try await command(root, base.merging(["op": "assign", "person_id": existing], uniquingKeysWith: { $1 }))
        XCTAssertEqual(assigned.0, 0)
        XCTAssertEqual(try speaker(recording).personId, existing)
    }

    func testVoiceHypothesisConfirmationCorrectionAndDeletionReexport() async throws {
        let (root, recording) = try fixture(legacy: false)
        let bank = VoiceBank(root: root)
        let embedding = VoiceEmbedding(speakerId: "reference", cleanSeconds: 6, intervals: [.init(start: 2, end: 8)], vector: vector)
        let target = try XCTUnwrap(bank.assign(recordingId: "past", speakerId: "reference", intervals: embedding.intervals,
            selection: .name("Маша", createNew: false), embedding: embedding,
            model: VoiceModel(engine: model.engine, engineVersion: model.engineVersion, id: model.id.rawValue, revision: model.revision),
            origin: .manual))
        let initial = await refresh(root, recording)
        XCTAssertEqual(initial, 0)
        XCTAssertEqual(try speaker(recording).source, .voiceBank)
        XCTAssertEqual(try speaker(recording).personId, target)
        XCTAssertEqual(try speaker(recording).coverage, 1)
        XCTAssertEqual(try bank.list().first?.samples.count, 1)
        let base: [String: Any] = ["recording_dir": recording.path, "speaker_id": "speaker"]
        let confirmation = try await command(root, base.merging(["op": "confirm"], uniquingKeysWith: { $1 }))
        XCTAssertEqual(confirmation.0, 0)
        XCTAssertEqual(try speaker(recording).source, .manual)
        XCTAssertEqual(try bank.list().first?.samples.count, 2)
        let corrected = try await command(root, base.merging(["op": "assign", "name": "Ирина"], uniquingKeysWith: { $1 }))
        XCTAssertEqual(corrected.0, 0)
        XCTAssertEqual(try bank.list().first(where: { $0.personId == target })?.samples.count, 1)
        XCTAssertEqual(try speaker(recording).name, "Ирина")
        let correctedId = try XCTUnwrap(try speaker(recording).personId)
        let deletion = try await command(root, ["op": "delete", "person_id": correctedId])
        XCTAssertEqual(deletion.0, 0)
        let updated = try await command(root, ["op": "refresh", "recording_dirs": [recording.path]])
        XCTAssertEqual(updated.0, 0)
        XCTAssertNil(try speaker(recording).name)
    }

    func testLockedRecordingReturnsBusyBeforeCreatingABank() async throws {
        let (root, recording) = try fixture(legacy: false)
        let lock = try RecordingProcessingLock(directory: recording)
        defer { withExtendedLifetime(lock) {} }
        let result = try await command(root, ["op": "assign", "recording_dir": recording.path,
                                              "speaker_id": "speaker", "name": "Анна"])
        XCTAssertEqual(result.0, 75)
        XCTAssertEqual((result.1["error"] as? [String: String])?["code"], "busy")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices").path))
    }

    func testOverlappingClustersCannotShareAutomaticPerson() throws {
        let (root, _) = try fixture(legacy: false)
        let bank = VoiceBank(root: root)
        let embedding = VoiceEmbedding(speakerId: "sample", cleanSeconds: 6, intervals: [.init(start: 2, end: 8)], vector: vector)
        let voiceModel = VoiceModel(engine: model.engine, engineVersion: model.engineVersion, id: model.id.rawValue, revision: model.revision)
        _ = try bank.assign(recordingId: "old", speakerId: "sample", intervals: embedding.intervals,
                            selection: .name("Маша", createNew: false), embedding: embedding, model: voiceModel, origin: .manual)
        let snapshot = try bank.snapshot(recordingId: "new", model: voiceModel)
        let match = VoiceHypothesis(match: snapshot.match(embedding), cleanSeconds: 6)
        func speakers(second: SpeechInterval, corrections: [SpeakerOverrides.Correction] = []) -> [TranscriptSpeaker] {
            let empty = TrackTranscript(language: "und", segments: [], speech: [])
            return TranscriptBuilder.build(mic: empty, system: empty, clusters: [
                TranscriptSpeaker(id: "one", track: .system, intervals: [track]),
                TranscriptSpeaker(id: "two", track: .system, intervals: [second]),
            ], screen: [], ownerName: nil, overrides: SpeakerOverrides(overrides: corrections),
               voiceHypotheses: ["one": match, "two": match]).speakers.filter { $0.track == .system }
        }
        XCTAssertEqual(speakers(second: .init(7, 13)).compactMap(\.personId).count, 0)
        XCTAssertEqual(speakers(second: .init(8, 14)).compactMap(\.personId).count, 2)
        let person = try XCTUnwrap(bank.list().first)
        let manual = SpeakerOverrides.Correction(speakerId: "one", name: person.name, personId: person.personId, intervals: [track])
        XCTAssertEqual(speakers(second: .init(7, 13), corrections: [manual]).compactMap(\.source), [.manual])
    }
}
