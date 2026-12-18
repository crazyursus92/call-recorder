import Foundation
import XCTest
@testable import VoiceBank

final class PeopleFilesTests: XCTestCase {
    private let model = VoiceModel(engine: "FluidAudio", engineVersion: "0.18.7", id: "community-1", revision: "fixed")
    private let spans = [VoiceInterval(start: 2, end: 8)]

    private func root() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("people-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: path) }
        return path
    }

    private func embedding(_ id: String, _ a: Float) -> VoiceEmbedding {
        .init(speakerId: id, cleanSeconds: 6, intervals: spans, vector: [a, 1 - a] + Array(repeating: 0, count: 254))
    }

    func testEnsurePersonFindsByNameOrAlias() throws {
        let bank = VoiceBank(root: try root())
        let first = try bank.ensurePerson(name: "Ирина Соколова", aliases: ["Ира"])
        XCTAssertTrue(first.created)
        let again = try bank.ensurePerson(name: "ира", aliases: ["Irina Sokolova"])
        XCTAssertEqual(again.personId, first.personId)
        XCTAssertFalse(again.created)
        let person = try XCTUnwrap(bank.list().first)
        XCTAssertEqual(person.name, "Ирина Соколова")
        XCTAssertEqual(Set(person.aliases), ["Ира", "Irina Sokolova"])
        XCTAssertEqual(try bank.findPerson(name: "IRINA sokolova"), first.personId)
        XCTAssertNil(try bank.findPerson(name: "Олег"))
        XCTAssertEqual(person.samples.count, 0)
    }

    func testBackupRestoreKeepsPeopleAndPreviousFile() throws {
        let source = VoiceBank(root: try root())
        XCTAssertNil(try source.backupData(), "Банка ещё нет — копии нет")
        let id = try XCTUnwrap(source.assign(recordingId: "rec", speakerId: "c1", intervals: spans,
                                             selection: .name("Олег Минин", createNew: false),
                                             embedding: embedding("c1", 1), model: model, origin: .manual))
        let data = try XCTUnwrap(source.backupData())

        let target = VoiceBank(root: try root())
        _ = try target.ensurePerson(name: "Другой")
        XCTAssertThrowsError(try target.restore(data, replace: false))
        try target.restore(data, replace: true)
        let people = try target.list()
        XCTAssertEqual(people.map(\.personId), [id])
        XCTAssertEqual(people.first?.samples.count, 1)
        let kept = try FileManager.default.contentsOfDirectory(atPath: target.directory.path)
            .filter { $0.hasPrefix("voicebank.sqlite.before-restore-") }
        XCTAssertEqual(kept.count, 1)
        let mode = try FileManager.default.attributesOfItem(atPath: target.databaseURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertThrowsError(try target.restore(Data("not sqlite".utf8), replace: true))
        XCTAssertEqual(try target.list().map(\.personId), [id], "Битая копия не заменяет банк")
    }

    func testFilesFollowBankAndKeepNotes() throws {
        let root = try root()
        let recordings = root.appendingPathComponent("recordings")
        let meeting = recordings.appendingPathComponent("20261210-110002-ab12")
        try FileManager.default.createDirectory(at: meeting, withIntermediateDirectories: true)
        try Data(#"{"window_title":"Синк по складу"}"#.utf8).write(to: meeting.appendingPathComponent("meta.json"))
        let bank = VoiceBank(root: root)
        let files = PeopleFiles(root: root, recordingFolders: [recordings])
        let oleg = try XCTUnwrap(bank.assign(recordingId: "20261210-110002-ab12", speakerId: "c1", intervals: spans,
                                             selection: .name("Олег \"Минин\"", createNew: false),
                                             embedding: embedding("c1", 1), model: model, origin: .manual))
        let ira = try bank.ensurePerson(name: "Ира", aliases: ["Ирина"]).personId
        XCTAssertEqual(try files.sync(), 2)

        var text = try String(contentsOf: files.url(personId: oleg), encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("---\nid: \(oleg)\nname: \"Олег \\\"Минин\\\"\"\naliases: []\n"), text)
        XCTAssertTrue(text.contains("- 2026-12-10 · Синк по складу (`20261210-110002-ab12`)"), text)
        // Человек пишет заметки в своём файле: пересборка их не теряет.
        try (text + "Любит короткие созвоны.\n").write(to: files.url(personId: oleg), atomically: true, encoding: .utf8)
        try files.appendNotes("Работает со складом.", personId: ira)
        _ = try bank.rename(personId: oleg, name: "Олег Минин", aliases: ["Олежка"])
        try files.sync()
        text = try String(contentsOf: files.url(personId: oleg), encoding: .utf8)
        XCTAssertTrue(text.contains("# Олег Минин") && text.contains("Также: Олежка"))
        XCTAssertTrue(text.hasSuffix("## Заметки\n\nЛюбит короткие созвоны.\n"), text)

        // Встреча из перенесённых заметок и слияние: заметки и встречи уходят к цели, файл источника удаляется.
        try files.addImportedMeetings([ira: ["20261211-093000-xyz1"]])
        XCTAssertEqual(try bank.merge(sourceId: ira, targetId: oleg), oleg)
        try files.sync(movedNotes: [ira: oleg])
        text = try String(contentsOf: files.url(personId: oleg), encoding: .utf8)
        XCTAssertTrue(text.contains("Любит короткие созвоны.\n\nРаботает со складом."), text)
        XCTAssertTrue(text.contains("2026-12-11 · Встреча (`20261211-093000-xyz1`)") || text.contains("2026-12-11 · 20261211-093000-xyz1"), text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.url(personId: ira).path))
        let mode = try FileManager.default.attributesOfItem(atPath: files.url(personId: oleg).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
}
