import XCTest
@testable import LibraryKit

final class TranscriptTests: XCTestCase {
    func data() throws -> TranscriptData { try TranscriptLoader.parse(Data(Fixtures.transcript.utf8)) }

    func testParseSortsAndIgnoresUnknownFields() throws {
        let t = try data()
        XCTAssertEqual(t.segments.map(\.id), ["m-1", "s-1", "s-2", "s-3"])
        XCTAssertEqual(t.language, "ru")
    }

    func testUnsupportedAndCorruptSchema() {
        XCTAssertThrowsError(try TranscriptLoader.parse(Data(#"{"schema":2,"segments":[]}"#.utf8))) {
            XCTAssertEqual($0 as? TranscriptError, .unsupportedSchema(2))
            XCTAssertTrue(($0 as? TranscriptError)!.localizedDescription.contains("более новой"))
        }
        XCTAssertThrowsError(try TranscriptLoader.parse(Data("[1]".utf8))) { XCTAssertEqual($0 as? TranscriptError, .corrupt) }
        XCTAssertThrowsError(try TranscriptLoader.parse(Data(#"{"language":"ru"}"#.utf8))) { XCTAssertEqual($0 as? TranscriptError, .corrupt) }
    }

    func testBadSegmentsAreDropped() throws {
        let t = try TranscriptLoader.parse(Data(#"{"schema":1,"segments":[{"id":"a","start_sec":3,"end_sec":2,"track":"mic","text":"x"},{"id":"b","start_sec":0,"end_sec":1,"track":"mic","text":"ok"},{"id":"c","start_sec":-1,"end_sec":1,"track":"mic","text":"x"}],"speakers":[]}"#.utf8))
        XCTAssertEqual(t.segments.map(\.id), ["b"])
    }

    func testPresentationNamesAndGuessHints() throws {
        let p = TranscriptPresenter.present(try data())
        XCTAssertEqual(p.lines.map(\.name), ["Я", "Анна", "Собеседник 2", "Собеседник"])
        XCTAssertEqual(p.lines[2].text, "Привет, как дела?", "серии пробелов схлопываются")
        XCTAssertTrue(p.lines[1].isGuess); XCTAssertFalse(p.lines[0].isGuess); XCTAssertFalse(p.lines[2].isGuess)
        let hint = try XCTUnwrap(p.lines[1].hint)
        XCTAssertTrue(hint.contains("92 %") && hint.contains("55 %") && hint.contains("предположение"), hint)
        XCTAssertNil(p.lines[0].hint)
        XCTAssertEqual(p.lines[0].colorIndex, 0)
        XCTAssertNotEqual(p.lines[1].colorIndex, p.lines[2].colorIndex)
        XCTAssertEqual(p.duration, 10)
        XCTAssertEqual(p.legend.count, 3)
        XCTAssertEqual(p.ribbon.filter { $0.track == "mic" }.count, 1)
    }

    func testManualAndOwnerNamesAreExact() throws {
        let t = TranscriptData(language: "ru", segments: [.init(id: "a", start: 0, end: 1, track: "system", speakerID: "s1", text: "x")],
                               speakers: [.init(id: "s1", track: "system", name: "Борис", source: "manual", confidence: nil, coverage: nil, intervals: [])])
        let line = TranscriptPresenter.present(t).lines[0]
        XCTAssertEqual(line.name, "Борис"); XCTAssertFalse(line.isGuess)
    }

    func testLocatorFindsCurrentLineAndHandlesOverlap() throws {
        let lines = TranscriptPresenter.present(try data()).lines   // m-1 1–4, s-1 4.5–6, s-2 5–8, s-3 9–10
        XCTAssertNil(LineLocator.index(at: 0.5, in: lines))
        XCTAssertEqual(lines[LineLocator.index(at: 1.0, in: lines)!].id, "m-1")
        XCTAssertEqual(lines[LineLocator.index(at: 3.99, in: lines)!].id, "m-1")
        XCTAssertNil(LineLocator.index(at: 4.2, in: lines))
        XCTAssertEqual(lines[LineLocator.index(at: 4.2, in: lines, grace: 1)!].id, "m-1", "пауза короче grace")
        XCTAssertNil(LineLocator.index(at: 4.2, in: lines, grace: 0.1))
        XCTAssertEqual(lines[LineLocator.index(at: 5.5, in: lines)!].id, "s-2", "при пересечении — начавшаяся позже")
        XCTAssertEqual(lines[LineLocator.index(at: 7.0, in: lines)!].id, "s-2")
        XCTAssertEqual(lines[LineLocator.index(at: 9.5, in: lines)!].id, "s-3")
        XCTAssertNil(LineLocator.index(at: 11, in: lines))
        XCTAssertNil(LineLocator.index(at: 1, in: []))
    }

    func testExportMarkdownPrefersPublishedFileAndFallsBack() throws {
        let root = Fixtures.tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let dir = Fixtures.recording(in: root, id: "20261216-120000-aaaa", title: "A/B: итоги?", processing: Fixtures.allDone, transcript: Fixtures.transcript)
        let m = MeetingLoader.load(dir, folder: .current)!
        XCTAssertTrue(try XCTUnwrap(TranscriptExport.markdown(for: m)).contains("**Анна** (system)"))
        try "# Расшифровка\n\nготовый\n".write(to: dir.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        XCTAssertTrue(TranscriptExport.markdown(for: m)!.contains("готовый"))
        XCTAssertEqual(TranscriptExport.suggestedFileName(m), "A-B- итоги-.md")
        XCTAssertTrue(TranscriptExport.plain(TranscriptPresenter.present(try data())).hasPrefix("[0:01] Я: Добрый день"))
    }
}
