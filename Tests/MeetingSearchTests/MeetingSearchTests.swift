import XCTest
@testable import MeetingSearch

final class MeetingSearchTests: XCTestCase {
    private let doc = MeetingDocument(
        title: "Созвон с Ozon",
        summaries: ["## Договорённости\n- С Ozon решили перенести поставку на январь.\n- Цены не меняем."],
        transcript: "**Анна** [00:01]: Привет.\n**Борис** [00:05]: По Озону — ждём ответа склада.\n**Анна** [00:09]: Поставку на январь, ок.")

    func testAllTermsRequiredAcrossSources() {
        XCTAssertFalse(MeetingSearch.snippets(doc, query: "ozon январь").isEmpty)
        XCTAssertTrue(MeetingSearch.snippets(doc, query: "ozon марте").isEmpty)
        XCTAssertTrue(MeetingSearch.snippets(doc, query: "   ").isEmpty)
    }

    func testCaseAndDiacriticsIgnoredAndSummaryBeforeTranscript() {
        let snippets = MeetingSearch.snippets(doc, query: "ПОСТАВКУ январь")
        XCTAssertEqual(snippets.first, SearchSnippet(source: .summary, text: "- С Ozon решили перенести поставку на январь."))
        XCTAssertEqual(snippets.map(\.source), [.summary, .transcript])
    }

    func testTitleRanksFirstOnEqualScoreAndLimit() {
        let snippets = MeetingSearch.snippets(doc, query: "ozon")
        XCTAssertEqual(snippets.first?.source, .title)
        XCTAssertEqual(snippets.count, 2)
        XCTAssertEqual(MeetingSearch.snippets(doc, query: "ozon", limit: 1).count, 1)
    }

    func testLongLineIsCutAroundTheMatch() {
        let line = String(repeating: "а", count: 500) + " ключ " + String(repeating: "б", count: 500)
        let snippet = MeetingSearch.snippets(MeetingDocument(title: "", summaries: [], transcript: line), query: "ключ")[0].text
        XCTAssertTrue(snippet.contains("ключ"))
        XCTAssertTrue(snippet.hasPrefix("…") && snippet.hasSuffix("…"))
        XCTAssertLessThanOrEqual(snippet.count, MeetingSearch.snippetLength + 2)
    }

    func testAnalysisFileDecodingIgnoresForeignSchemaAndEmptyTexts() {
        let ok = #"{"schema":1,"results":[{"template":"summary","service":"x","created_at":"2026-12-18T10:00:00Z","transcript_sha256":"a","text":"Итог"},{"template":"decisions","service":"x","created_at":"2026-12-18T10:00:00Z","transcript_sha256":"a","text":""}]}"#
        XCTAssertEqual(AnalysisTexts.decode(Data(ok.utf8)), [.init(template: "summary", text: "Итог", createdAt: "2026-12-18T10:00:00Z")])
        XCTAssertEqual(AnalysisTexts.decode(Data(#"{"schema":2,"results":[]}"#.utf8)), [])
        XCTAssertEqual(AnalysisTexts.decode(Data("мусор".utf8)), [])
    }
}
