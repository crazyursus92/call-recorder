import LLMKit
import XCTest
@testable import AnalysisKit
@testable import LibraryKit

/// Заглушка сервиса: отвечает по шаблону и считает вызовы. Настоящие Claude и ChatGPT не запускаются.
private final class Echo: LLMProvider, @unchecked Sendable {
    let id = "claude-code", displayName = "echo"
    private(set) var prompts: [String] = []
    func isAvailable() async -> Availability { .found(path: "/echo", version: nil) }
    func run(prompt: String, input: URL, timeout: TimeInterval) async throws -> LLMResult {
        prompts.append(prompt)
        let text = prompt.contains("Выпиши из расшифровки все принятые решения")
            ? "## Решения\n- Витрину запускаем в понедельник.\n## Задачи\n- Анна: макет к пятнице."
            : "- Обсудили витрину «Ромашка»."
        return LLMResult(text: text, provider: id, model: "echo-1", duration: 0)
    }
}

final class AutoAnalysisTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("auto-analysis-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func meeting(_ text: String?) throws -> MeetingSummary {
        let directory = root.appendingPathComponent("20261216-120000-auto", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let text {
            let json = """
            {"schema":1,"language":"ru","segments":[
             {"id":"m-1","start_sec":1,"end_sec":4,"track":"mic","speaker_id":"owner","text":"\(text)"}
            ],"speakers":[{"id":"owner","track":"mic","source":"owner","intervals":[]}]}
            """
            try json.write(to: directory.appendingPathComponent("transcript.json"), atomically: true, encoding: .utf8)
        }
        return MeetingSummary(id: directory.lastPathComponent, directory: directory, folder: .current, title: "Планёрка",
                              startedAt: Date(timeIntervalSince1970: 1_797_000_000), durationSec: 4, appBundle: "manual",
                              appName: "Вручную", split: nil, status: .ready, hasTranscript: text != nil, hasAudio: true, asrModel: nil)
    }

    func testRunsSummaryAndDecisionsOnceUntilTranscriptChanges() async throws {
        let meeting = try meeting("Запускаем витрину в понедельник")
        let echo = Echo()
        let runner = AnalysisRunner(temporaryRoot: root, makeProvider: { _ in echo })
        XCTAssertEqual(AutoAnalysis.pending(in: meeting.directory).map(\.id), ["summary", "decisions"])

        let first = await AutoAnalysis.run(meeting: meeting, service: .claude, runner: runner)
        XCTAssertEqual(first, [.init(template: "summary", error: nil), .init(template: "decisions", error: nil)])
        let digest = MeetingDigest.make(records: AnalysisStore.load(meeting.directory),
                                        fingerprint: AnalysisStore.transcriptFingerprint(meeting.directory))
        XCTAssertEqual(digest.summary?.text, "- Обсудили витрину «Ромашка».")
        XCTAssertEqual(digest.tasks?.text, "- Анна: макет к пятнице.")
        XCTAssertEqual(digest.decisions?.text, "- Витрину запускаем в понедельник.")

        let again = await AutoAnalysis.run(meeting: meeting, service: .claude, runner: runner)
        XCTAssertEqual(again, [], "Свежий разбор повторно не делается")
        XCTAssertEqual(echo.prompts.count, 2)

        _ = try self.meeting("Запуск переносим на вторник")
        XCTAssertEqual(AutoAnalysis.pending(in: meeting.directory).map(\.id), ["summary", "decisions"], "Расшифровка изменилась")
    }

    func testNothingWithoutTranscriptAndStopsWithoutSpeech() async throws {
        let empty = try meeting(nil)
        XCTAssertEqual(AutoAnalysis.pending(in: empty.directory), [])

        let silent = try meeting("")
        let echo = Echo()
        let outcomes = await AutoAnalysis.run(meeting: silent, service: .chatGPT,
                                              runner: AnalysisRunner(temporaryRoot: root, makeProvider: { _ in echo }))
        XCTAssertEqual(outcomes.count, 1, "Без речи второй шаблон не запускается")
        XCTAssertEqual(outcomes.first?.error, AnalysisError.noSpeech.userMessage)
        XCTAssertEqual(echo.prompts, [])
    }

    func testKeysMatchSettings() {
        // Те же значения у настроек основного приложения (Keys, SettingsBridgeHost.analysisServices).
        XCTAssertEqual(AutoAnalysis.enabledKey, "autoAnalysis")
        XCTAssertEqual(AutoAnalysis.serviceKey, "analysisService")
        XCTAssertEqual(AnalysisService.allCases.map(\.rawValue), ["claude-code", "codex-cli", "ollama", "anthropic-api", "openai-api"])
    }

    func testServiceFallsBackToClaude() {
        XCTAssertEqual(AutoAnalysis.service("codex-cli"), .chatGPT)
        XCTAssertEqual(AutoAnalysis.service(nil), .claude)
        XCTAssertEqual(AutoAnalysis.service("что-то"), .claude)
    }
}
