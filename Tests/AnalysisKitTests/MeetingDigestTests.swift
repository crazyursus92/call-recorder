@testable import AnalysisKit
import XCTest

final class MeetingDigestTests: XCTestCase {
    private func record(_ template: String, _ text: String, sha: String = "t1", service: String = "claude-code") -> AnalysisRecord {
        AnalysisRecord(template: template, service: service, model: nil, createdAt: Date(timeIntervalSince1970: 0),
                       transcriptSHA256: sha, text: text)
    }

    func testImportedSummaryIsSplitIntoThreeTabs() {
        let text = """
        ## Резюме

        - Обсудили запуск витрины «Ромашка».

        ## Решения и договорённости

        - Запуск переносим на понедельник.

        ## Задачи

        - Петя Иванов готовит макет к пятнице.
        """
        let digest = MeetingDigest.make(records: [record("summary", text, service: "Архив заметок")], fingerprint: "t1")
        XCTAssertEqual(digest.summary?.text, "- Обсудили запуск витрины «Ромашка».")
        XCTAssertEqual(digest.decisions?.text, "- Запуск переносим на понедельник.")
        XCTAssertEqual(digest.tasks?.text, "- Петя Иванов готовит макет к пятнице.")
        XCTAssertEqual(digest.summary?.service, "Архив заметок")
        XCTAssertEqual(digest.summary?.isStale, false)
    }

    func testPlainSummaryGoesWholeToSummaryTab() {
        let text = "- Тема 1: бюджет\n- Тема 2: найм\n\n### Основные темы\n- ещё"
        let digest = MeetingDigest.make(records: [record("summary", text)], fingerprint: "t1")
        XCTAssertEqual(digest.summary?.text, text)
        XCTAssertNil(digest.tasks)
        XCTAssertNil(digest.decisions)
    }

    func testDedicatedDecisionsWinOverSummarySections() {
        let general = "## Резюме\n- Итог\n## Задачи\n- старая задача\n## Решения\n- старое решение"
        let dedicated = "**Решения:**\n- новое решение\n\n**Задачи:**\n- Оля: отчёт — срок не указан"
        let digest = MeetingDigest.make(records: [record("summary", general), record("decisions", dedicated, sha: "t0")],
                                        fingerprint: "t1")
        XCTAssertEqual(digest.summary?.text, "- Итог")
        XCTAssertEqual(digest.decisions?.text, "- новое решение")
        XCTAssertEqual(digest.tasks?.text, "- Оля: отчёт — срок не указан")
        XCTAssertEqual(digest.tasks?.isStale, true)
        XCTAssertEqual(digest.summary?.isStale, false)
    }

    func testDedicatedWithoutHeadingsFillsDecisionsAndKeepsSummaryTasks() {
        let digest = MeetingDigest.make(records: [record("summary", "## Резюме\n- a\n## Задачи\n- b"),
                                                  record("decisions", "- решили всё")], fingerprint: nil)
        XCTAssertEqual(digest.decisions?.text, "- решили всё")
        XCTAssertEqual(digest.tasks?.text, "- b")
        XCTAssertEqual(digest.decisions?.isStale, false)
    }

    func testPlainColonHeadingsAndPreamble() {
        let parts = MeetingDigest.split("Короткое вступление.\n\nЗадачи:\n- x\nДоговорённости:\n- y")
        XCTAssertEqual(parts[.summary], "Короткое вступление.")
        XCTAssertEqual(parts[.tasks], "- x")
        XCTAssertEqual(parts[.decisions], "- y")
    }

    func testOrdinaryLinesAreNotHeadings() {
        XCTAssertNil(MeetingDigest.heading("- Задачи распределили между командами:"))
        XCTAssertNil(MeetingDigest.heading("Обсуждали, кто берёт задачи на спринт:"))
        XCTAssertEqual(MeetingDigest.heading("### Action points"), .tasks)
        XCTAssertEqual(MeetingDigest.heading("**Итоги встречи**"), .summary)
        XCTAssertNil(MeetingDigest.heading("## Открытые вопросы"))
    }

    func testEmptyAndUnknownTemplates() {
        XCTAssertTrue(MeetingDigest.make(records: [], fingerprint: nil).isEmpty)
        XCTAssertTrue(MeetingDigest.make(records: [record("questions", "- вопрос")], fingerprint: nil).isEmpty)
        XCTAssertTrue(MeetingDigest.make(records: [record("summary", "  \n ")], fingerprint: nil).isEmpty)
    }
}
