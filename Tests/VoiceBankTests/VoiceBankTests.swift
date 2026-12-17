import Foundation
import XCTest
@testable import VoiceBank

final class VoiceBankTests: XCTestCase {
    private let model = VoiceModel(engine: "FluidAudio", engineVersion: "0.18.7", id: "community-1", revision: "fixed")
    private let spans = [VoiceInterval(start: 2, end: 8)]

    private func root() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("voices-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: path) }
        return path
    }

    private func embedding(_ id: String, _ a: Float, _ b: Float = 0) -> VoiceEmbedding {
        .init(speakerId: id, cleanSeconds: 6, intervals: spans,
              vector: [a, b] + Array(repeating: 0, count: 254))
    }

    @discardableResult
    private func assign(_ bank: VoiceBank, record: String = "record", speaker: String = "cluster",
                        selection: VoiceSelection, vector: VoiceEmbedding? = nil, model chosenModel: VoiceModel? = nil) throws -> String? {
        try bank.assign(recordingId: record, speakerId: speaker, intervals: spans, selection: selection,
                        embedding: vector, model: chosenModel ?? model, origin: .manual)
    }

    func testThresholdMarginAndModelIsolation() throws {
        let bank = VoiceBank(root: try root())
        let query = embedding("q", 1)
        let candidate = try XCTUnwrap(assign(bank, selection: .name("Анна", createNew: false), vector: embedding("cluster", 0.75, 0.66)))
        let otherModel = VoiceModel(engine: "FluidAudio", engineVersion: "0.18.7", id: "community-1", revision: "other")
        try assign(bank, speaker: "other-revision", selection: .name("Другая ревизия", createNew: false),
                   vector: embedding("other-revision", 1), model: otherModel)
        try assign(bank, speaker: "below", selection: .name("Ниже порога", createNew: false), vector: embedding("below", 0.4, 0.92))
        let initial = try bank.snapshot(recordingId: "query", model: model)
        if case .person(let person, let score) = initial.match(query) {
            XCTAssertEqual(person.personId, candidate)
            XCTAssertGreaterThan(score, VoiceSnapshot.minimumSimilarity)
        } else { XCTFail("The confirmed same-model candidate should match") }
        if case .none = initial.match(embedding("q", -1)) {} else { XCTFail("Below-threshold sample matched") }

        try assign(bank, speaker: "close", selection: .name("Близкий", createNew: false), vector: embedding("close", 0.71, 0.70))
        if case .ambiguous = try bank.snapshot(recordingId: "query", model: model).match(query) {} else {
            XCTFail("The below-margin pair should be ambiguous")
        }
    }

    func testCorrectionMergeAndSecureDeletion() throws {
        let root = try root()
        let bank = VoiceBank(root: root)
        let marker = "VOICE-ERASE-1A93D5CAFBB"
        let first = try XCTUnwrap(assign(bank, selection: .name(marker, createNew: false), vector: embedding("cluster", 1)))
        let second = try XCTUnwrap(assign(bank, record: "another", speaker: "two",
            selection: .name("CorrectedName", createNew: false), vector: embedding("two", 0, 1)))
        try assign(bank, selection: .person(second), vector: embedding("cluster", 0.5, 0.5))
        XCTAssertEqual(try bank.list().first { $0.personId == first }?.samples.count, 0)
        XCTAssertEqual(try bank.list().first { $0.personId == second }?.recordingCount, 2)
        XCTAssertEqual(try bank.merge(sourceId: first, targetId: second), second)
        XCTAssertEqual(try bank.snapshot(recordingId: "record", model: model).person(first)?.personId, second)
        XCTAssertEqual(try bank.list().first?.aliases, [marker])
        // Сначала убеждаемся, что в файле действительно лежат имя и подтверждённый бинарный вектор.
        let url = root.appendingPathComponent("voices/voicebank.sqlite")
        let bytes = try Data(contentsOf: url)
        let vector = try XCTUnwrap(VoiceEmbedding.unitVector(embedding("cluster", 0.5, 0.5).vector))
        let packed = vector.map { $0.bitPattern.littleEndian }.withUnsafeBytes { Data($0) }
        XCTAssertNotNil(bytes.range(of: Data(marker.utf8)))
        XCTAssertNotNil(bytes.range(of: packed))
        try bank.delete(personId: second)
        XCTAssertTrue(try bank.list().isEmpty)
        let remaining = try Data(contentsOf: url)
        XCTAssertNil(remaining.range(of: Data(marker.utf8)))
        XCTAssertNil(remaining.range(of: Data("CorrectedName".utf8)))
        XCTAssertNil(remaining.range(of: packed))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + "-wal"))
        XCTAssertEqual(try bank.snapshot(recordingId: "record", model: model).corrections.first?.personId, nil)
    }

    func testFindsCanonicalNameAndAliasBeforeMakingAnyChanges() throws {
        let bank = VoiceBank(root: try root())
        let first = try XCTUnwrap(assign(bank, selection: .name("Анна Светлова", createNew: false)))
        try bank.rename(personId: first, name: "Анна Светлова", aliases: ["Анна"])
        let second = try XCTUnwrap(assign(bank, record: "two", selection: .name("АННА", createNew: true)))
        for (name, expected) in [(" АННА\t  Светлова ", [first]), (" анна ", [first, second])] {
            var prepared = false
            XCTAssertThrowsError(try bank.assign(recordingId: "ghost", speakerId: "cluster", intervals: spans,
                selection: .name(name, createNew: false), embedding: nil, model: nil, origin: .confirmed) { prepared = true }) { error in
                guard case VoiceBankError.personExists(let candidates) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(Set(candidates.map(\.personId)), Set(expected))
            }
            XCTAssertFalse(prepared)
        }
        XCTAssertEqual(try bank.list().count, 2)
        XCTAssertTrue(try bank.snapshot(recordingId: "ghost", model: model).corrections.isEmpty)
    }

    func testConcurrentFirstWritersAndDuplicateRace() async throws {
        let root = try root()
        let spans = spans
        let results = await withTaskGroup(of: String.self, returning: [String].self) { group in
            for index in 0..<12 {
                group.addTask {
                    do {
                        _ = try VoiceBank(root: root).assign(recordingId: "record-\(index)", speakerId: "speaker",
                            intervals: spans, selection: .name("Same person", createNew: false),
                            embedding: nil, model: nil, origin: .manual)
                        return "created"
                    } catch VoiceBankError.personExists { return "duplicate" }
                    catch { return "unexpected: \(error)" }
                }
            }
            var results: [String] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(results.filter { $0 == "created" }.count, 1, "\(results)")
        XCTAssertEqual(results.filter { $0 == "duplicate" }.count, 11, "\(results)")
        XCTAssertEqual(try VoiceBank(root: root).list().count, 1)
    }

    func testCorruptDatabaseIsNotRecreated() throws {
        let root = try root()
        let directory = root.appendingPathComponent("voices")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent("voicebank.sqlite")
        let bytes = Data(repeating: 0x41, count: 960)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: bytes, attributes: [.posixPermissions: 0o600]))
        XCTAssertThrowsError(try VoiceBank(root: root).list())
        XCTAssertThrowsError(try assign(VoiceBank(root: root), selection: .name("Another", createNew: true)))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
}
