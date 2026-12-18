import Foundation
import ProcessKit
import VoiceBank
import XCTest
@testable import NotesImport

final class NotesImportTests: XCTestCase {
    private var home: URL!
    private var vault: URL!
    private var recordings: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("notes-import-\(UUID().uuidString)")
        vault = home.appendingPathComponent("vault")
        recordings = home.appendingPathComponent("recordings")
        for folder in ["work", "Люди", "personal", "hr"] {
            try FileManager.default.createDirectory(at: vault.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    private func put(_ text: String, _ path: String) throws {
        try text.write(to: vault.appendingPathComponent(path), atomically: true, encoding: .utf8)
    }

    private let recorderNote = """
    ---
    title: 'Синк по ''складу'''
    date: 2026-12-10 11:00
    duration_sec: 95
    participants:
    - Валентин Петров [Valentin Petrov] (владелец записи)
    - Ирина Соколова [Спикер 1] (аналитик)
    transcript_role: main
    source: s3-recorder
    s3_recording_id: 20261210-110002-ab12
    app: us.zoom.xos
    app_name: zoom.us
    todoist_tasks:
      - id: x
    ---

    # Синк по складу

    ## Summary

    Обсудили [[Plaud/Люди/Ирина Соколова|Ирину]] и склад.

    ## Решения / договорённости

    - Переносим релиз. ^t0003

    ## Action points

    - [ ] Проверить остатки

    ## Полная расшифровка (Whisper + pyannote)

    _Способ: Whisper + pyannote_

    **[00:01] Valentin Petrov:** Привет, начнём. ^t0000

    **[00:04] Спикер 1:** Давайте про [[Plaud/Люди/Ирина Соколова|склад]]. ^t0001

    **[01:02] [[Plaud/Люди/Ирина Соколова|Ира Соколова]]:** Остатки сходятся. ^t0002
    """

    private let plaudNote = """
    ---
    title: Планирование
    date: 2026-12-11 09:30
    duration_sec: 600
    participants:
    - Валентин Петров [Спикер 2] (ведёт)
    - Олег Минин [Спикер 1]
    transcript_role: main
    plaud_file_id: f_0123
    ---

    ## Полная расшифровка (Plaud)

    **[0:00:05] Спикер 1:** План на неделю.

    **[1:00:00] Спикер 2:** Договорились.
    """

    private let personCard = """
    ---
    type: plaud-person
    plaud_person: Ирина Соколова
    ---

    # Ирина Соколова

    _Страница генерируется автоматически._

    ## Сводка

    - Ведёт склад, см. [[Plaud/work/x|встречу]].
    """

    private func importer(dryRun: Bool = false) -> NotesImporter {
        NotesImporter(root: home, recordings: recordings, ownerNames: ["Валентин Петров"], dryRun: dryRun,
                      now: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testParsesNote() {
        let note = VaultNote(text: recorderNote.replacingOccurrences(of: "\n    ", with: "\n").replacingOccurrences(of: "    ---", with: "---"))
        XCTAssertEqual(note.title, "Синк по 'складу'")
        XCTAssertEqual(note.recordingId, "20261210-110002-ab12")
        XCTAssertEqual(note.participants.first, .init(name: "Валентин Петров", label: "Valentin Petrov", isOwner: true))
        XCTAssertEqual(note.lines.map(\.speaker), ["Valentin Petrov", "Спикер 1", "Ира Соколова"])
        XCTAssertEqual(note.lines.map(\.start), [1, 4, 62])
        XCTAssertEqual(note.lines[1].text, "Давайте про склад.")
        XCTAssertEqual(note.personLinks["Ирина Соколова"], ["Ирину", "склад", "Ира Соколова"])
        XCTAssertEqual(VaultNote.line("**[1:02:03] А:** Б")?.start, 3723)
        XCTAssertNil(VaultNote.line("**[ab] А:** Б"))
    }

    private func dedent(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("    ") ? String($0.dropFirst(4)) : String($0) }.joined(separator: "\n")
    }

    func testImportsMeetingsPeopleAndSkipsPrivateFolders() throws {
        try put(dedent(recorderNote), "work/sync.md")
        try put(dedent(plaudNote), "work/plan (Plaud).md")
        try put(dedent(plaudNote).replacingOccurrences(of: "transcript_role: main", with: "transcript_role: comparison"),
                "work/plan (OpenAI).md")
        try put(dedent(recorderNote).replacingOccurrences(of: "20261210-110002-ab12", with: "20261201-100000-zz99"),
                "personal/private.md")
        try put(dedent(recorderNote).replacingOccurrences(of: "20261210-110002-ab12", with: "20261202-100000-hr00"), "hr/x.md")
        try put(dedent(personCard), "Люди/Ирина Соколова.md")
        try put("# Люди\n", "Люди/_Люди.md")
        // Два человека, которых в тексте одинаково зовут «Саша»: «Саша» не склеивает их.
        try put("---\nplaud_person: Александр Белов\n---\n\n## Сводка\n\n- [[Plaud/Люди/Александр Белов|Саша]]\n", "Люди/Александр Белов.md")
        try put("---\nplaud_person: Александра Белова\n---\n\n## Сводка\n\n- [[Plaud/Люди/Александра Белова|Саша]]\n", "Люди/Александра Белова.md")
        // Звук этой записи уже на Mac: расшифровка ляжет рядом, meta.json не трогается.
        let audio = recordings.appendingPathComponent("20261210-110002-ab12")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try Data("m".utf8).write(to: audio.appendingPathComponent("system.m4a"))
        try Data(#"{"recording_id":"20261210-110002-ab12"}"#.utf8).write(to: audio.appendingPathComponent("meta.json"))

        let dry = try importer(dryRun: true).run(vault: vault)
        XCTAssertEqual(dry.created.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.appendingPathComponent("transcript.json").path))
        XCTAssertTrue(try VoiceBank(root: home).list().isEmpty)

        let report = try importer().run(vault: vault)
        XCTAssertEqual(report.created.count, 2)
        XCTAssertEqual(report.withAudio, ["20261210-110002-ab12"])
        XCTAssertEqual(report.skippedVariants, 1)
        XCTAssertEqual(report.peopleAdded, 3)
        let names = try FileManager.default.contentsOfDirectory(atPath: recordings.path).sorted()
        XCTAssertEqual(names.count, 2, "personal и hr не переносятся: \(names)")

        let everyone = try VoiceBank(root: home).list()
        XCTAssertEqual(everyone.map(\.name).sorted(), ["Александр Белов", "Александра Белова", "Ирина Соколова"])
        XCTAssertTrue(everyone.allSatisfy { !$0.aliases.contains("Саша") })
        let people = everyone.filter { $0.name == "Ирина Соколова" }
        XCTAssertEqual(Set(people[0].aliases), ["Ирину", "склад", "Ира Соколова"])

        let transcript = try ProcessingJSON.read(Transcript.self, from: audio.appendingPathComponent("transcript.json"))
        XCTAssertEqual(transcript.segments.map(\.track), [.mic, .system, .system])
        XCTAssertEqual(transcript.segments.map(\.speakerId), ["owner", "s1", "s1"], "«Спикер 1» и «Ира Соколова» — один человек")
        XCTAssertEqual(transcript.speakers.first { $0.id == "s1" }?.personId, people[0].personId)
        XCTAssertEqual(transcript.speakers.first { $0.id == "owner" }?.name, "Валентин Петров")
        XCTAssertTrue(transcript.segments.allSatisfy { $0.endSec > $0.startSec })
        XCTAssertEqual(String(data: try Data(contentsOf: audio.appendingPathComponent("meta.json")), encoding: .utf8),
                       #"{"recording_id":"20261210-110002-ab12"}"#)
        let markdown = try String(contentsOf: audio.appendingPathComponent("transcript.md"), encoding: .utf8)
        XCTAssertTrue(markdown.hasPrefix("# Расшифровка\n\n[00:00:01.000] **Валентин Петров** (mic): Привет, начнём."))
        let analysis = try String(contentsOf: audio.appendingPathComponent("analysis.json"), encoding: .utf8)
        XCTAssertTrue(analysis.contains("Обсудили Ирину и склад.") && analysis.contains("Переносим релиз.") && !analysis.contains("^t0003"))
        let mode = try FileManager.default.attributesOfItem(atPath: audio.appendingPathComponent("transcript.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        let plaud = names.first { $0 != "20261210-110002-ab12" }!
        XCTAssertTrue(plaud.hasPrefix("20261211-093000-"))
        let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: recordings.appendingPathComponent("\(plaud)/meta.json"))) as! [String: Any]
        XCTAssertEqual(meta["app_name"] as? String, "Plaud")
        XCTAssertEqual(meta["window_title"] as? String, "Планирование")
        let plaudTranscript = try ProcessingJSON.read(Transcript.self, from: recordings.appendingPathComponent("\(plaud)/transcript.json"))
        XCTAssertEqual(plaudTranscript.segments.map(\.speakerId), ["s1", "owner"], "Спикер 2 — владелец по имени")
        XCTAssertNil(plaudTranscript.speakers.first { $0.id == "s1" }?.personId, "Незнакомый человек в банк не добавляется")

        let card = try String(contentsOf: home.appendingPathComponent("people/\(people[0].personId).md"), encoding: .utf8)
        XCTAssertTrue(card.contains("# Ирина Соколова"))
        XCTAssertTrue(card.contains("2026-12-10 · Синк по 'складу'"), card)
        XCTAssertTrue(card.contains("### Из архива встреч") && card.contains("Ведёт склад, см. встречу."), card)

        // Повторный перенос ничего не дублирует и не перезаписывает.
        let again = try importer().run(vault: vault)
        XCTAssertEqual(again.created, [])
        XCTAssertEqual(again.skippedExisting.count, 2)
        XCTAssertEqual(again.peopleKnown, 3)
        let cardAgain = try String(contentsOf: home.appendingPathComponent("people/\(people[0].personId).md"), encoding: .utf8)
        XCTAssertEqual(cardAgain.components(separatedBy: "### Из архива встреч").count, 2)
    }

    func testPlaceholders() {
        XCTAssertTrue(NotesImporter.isPlaceholder("Спикер 12"))
        XCTAssertTrue(NotesImporter.isPlaceholder("Не определено"))
        XCTAssertFalse(NotesImporter.isPlaceholder("Спикерова Анна"))
        XCTAssertTrue(NotesImporter.isPlaceholder("A·1"))
        XCTAssertEqual(NotesImporter.cleanSpeaker("Никита (Speaker 3)"), "Никита")
        XCTAssertEqual(NotesImporter.cleanSpeaker("Кирилл (B·2)"), "Кирилл")
        XCTAssertEqual(NotesImporter.cleanSpeaker("Иван (бухгалтер)"), "Иван (бухгалтер)")
        XCTAssertTrue(NotesImporter.isMeetingId("20261210-110002-ab12"))
        XCTAssertFalse(NotesImporter.isMeetingId("20261210-110002-AB12"))
    }
}
