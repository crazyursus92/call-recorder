import LLMKit
import XCTest
@testable import AnalysisKit
@testable import LibraryKit

/// Заглушка провайдера: запоминает, что получила, и отвечает, чем велено.
private final class Stub: LLMProvider, @unchecked Sendable {
    let id = "claude-code", displayName = "stub"
    var reply: @Sendable () async throws -> String = { "  Итог встречи  " }
    private(set) var prompt = "", input = "", inputPath = "", inputMode = 0, directoryMode = 0, calls = 0

    func isAvailable() async -> Availability { .found(path: "/stub", version: nil) }

    func run(prompt: String, input: URL, timeout: TimeInterval) async throws -> LLMResult {
        calls += 1
        self.prompt = prompt
        self.input = try String(contentsOf: input, encoding: .utf8)
        inputPath = input.path
        inputMode = mode(input)
        directoryMode = mode(input.deletingLastPathComponent())
        return LLMResult(text: try await reply(), provider: id, model: "stub-1", duration: 0)
    }
}

private func mode(_ url: URL) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1
}

final class AnalysisRunnerTests: XCTestCase {
    private var root: URL!
    private var stub: Stub!
    private var runner: AnalysisRunner!
    private var meeting: MeetingSummary!
    private var file: URL { meeting.directory.appendingPathComponent("analysis.json") }

    private static let transcript = """
    {"schema":1,"language":"ru","segments":[
     {"id":"m-1","start_sec":1,"end_sec":4,"track":"mic","speaker_id":"owner","text":"Секретная реплика про бюджет"},
     {"id":"s-1","start_sec":5,"end_sec":8,"track":"system","speaker_id":"s1","text":"Согласна, до пятницы"}
    ],"speakers":[
     {"id":"owner","track":"mic","source":"owner","intervals":[]},
     {"id":"s1","track":"system","name":"Анна","source":"screen","intervals":[]}
    ]}
    """

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("analysis-tests-\(UUID().uuidString)")
        let directory = root.appendingPathComponent("20261216-120000-abcd", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.transcript.write(to: directory.appendingPathComponent("transcript.json"), atomically: true, encoding: .utf8)
        meeting = MeetingSummary(id: directory.lastPathComponent, directory: directory, folder: .current, title: "Бюджет {{transcript}}",
                                 startedAt: Date(timeIntervalSince1970: 1_797_000_000), durationSec: 8, appBundle: "manual",
                                 appName: "Вручную", split: nil, status: .ready, hasTranscript: true, hasAudio: true, asrModel: nil)
        let stub = Stub()
        self.stub = stub
        runner = AnalysisRunner(temporaryRoot: root, makeProvider: { _ in stub })
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func run(_ template: PromptTemplate = .summary) async throws -> AnalysisRecord {
        try await runner.run(meeting: meeting, template: template, service: .claude)
    }

    private func assertFails(_ expected: AnalysisError, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await run(); XCTFail("ожидалась ошибка", file: file, line: line) }
        catch { XCTAssertEqual(error as? AnalysisError, expected, file: file, line: line) }
    }

    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("analysis-") }
    }

    func testSavesAndReadsResultWithPrivateRights() async throws {
        let record = try await run()
        XCTAssertEqual(record.text, "Итог встречи")
        XCTAssertEqual(mode(file), 0o600)
        let saved = try XCTUnwrap(AnalysisStore.load(meeting.directory).first)
        XCTAssertEqual(saved.template, "summary")
        XCTAssertEqual(saved.service, "claude-code")
        XCTAssertEqual(saved.model, "stub-1")
        XCTAssertEqual(saved.transcriptSHA256, AnalysisStore.transcriptFingerprint(meeting.directory))
        XCTAssertEqual(saved.createdAt.timeIntervalSince(record.createdAt), 0, accuracy: 1)
        let json = try String(contentsOf: file, encoding: .utf8)
        for key in ["\"schema\" : 1", "\"created_at\"", "\"transcript_sha256\""] { XCTAssertTrue(json.contains(key), key) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: meeting.directory.path).sorted(),
                       ["analysis.json", "transcript.json"])
    }

    func testOneResultPerTemplate() async throws {
        try await run()
        try await run(.questions)
        stub.reply = { "новое резюме" }
        try await run()
        let records = AnalysisStore.load(meeting.directory)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.first { $0.template == "summary" }?.text, "новое резюме")
    }

    func testTranscriptOnlyInFileNamesAndTemplateInPrompt() async throws {
        try await run(.decisions)
        XCTAssertFalse(stub.prompt.contains("Секретная реплика"))
        XCTAssertFalse(stub.prompt.contains("Согласна"))
        XCTAssertTrue(stub.input.contains("[0:01] Я: Секретная реплика про бюджет"))
        XCTAssertTrue(stub.input.contains("[0:05] Анна: Согласна, до пятницы"))
        XCTAssertTrue(stub.prompt.contains("Участники: Я, Анна."))
        XCTAssertTrue(stub.prompt.contains("принятые решения"))
        // {{transcript}} в названии встречи не раскрывается.
        XCTAssertTrue(stub.prompt.contains("«Бюджет {{transcript}}»"))
        XCTAssertEqual(stub.inputMode, 0o600)
        XCTAssertEqual(stub.directoryMode, 0o700)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stub.inputPath))
        XCTAssertEqual(try leftovers(), [])
    }

    func testChangedTranscriptMakesResultStale() async throws {
        let record = try await run()
        try Self.transcript.replacingOccurrences(of: "бюджет", with: "сроки")
            .write(to: meeting.directory.appendingPathComponent("transcript.json"), atomically: true, encoding: .utf8)
        XCTAssertNotEqual(record.transcriptSHA256, AnalysisStore.transcriptFingerprint(meeting.directory))
    }

    func testBrokenFileReadsAsEmptyAndIsReplaced() async throws {
        try "{не json".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(AnalysisStore.load(meeting.directory), [])
        try await run()
        XCTAssertEqual(AnalysisStore.load(meeting.directory).count, 1)
    }

    func testNewerSchemaIsNotOverwrittenAndNothingIsSent() async throws {
        let newer = #"{"schema":2,"results":[{"будущее":true}]}"#
        try newer.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(AnalysisStore.load(meeting.directory), [])
        await assertFails(.foreignResults)
        XCTAssertEqual(stub.calls, 0)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), newer)
    }

    func testErrorEmptyAnswerAndCancelKeepPreviousResult() async throws {
        try await run()
        let before = try Data(contentsOf: file)

        stub.reply = { throw LLMError.timeout(600) }
        do { try await run(); XCTFail("ожидалась ошибка") } catch { XCTAssertEqual(error as? LLMError, .timeout(600)) }
        stub.reply = { " \n " }
        await assertFails(.emptyAnswer)

        stub.reply = { try await Task.sleep(nanoseconds: 60_000_000_000); return "поздно" }
        let runner = runner!, meeting = meeting!
        let task = Task { try await runner.run(meeting: meeting, template: .summary, service: .claude) }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("ожидалась отмена") } catch { XCTAssertTrue(error is CancellationError) }

        // Провайдер не заметил отмену и всё же ответил — результат не сохраняется.
        stub.reply = { try? await Task.sleep(nanoseconds: 300_000_000); return "после отмены" }
        let ignoring = Task { try await runner.run(meeting: meeting, template: .summary, service: .claude) }
        try await Task.sleep(nanoseconds: 100_000_000)
        ignoring.cancel()
        do { _ = try await ignoring.value; XCTFail("ожидалась отмена") } catch { XCTAssertTrue(error is CancellationError) }

        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try leftovers(), [])
    }

    func testDeletedRecordingIsNotRecreated() async throws {
        let directory = meeting.directory
        stub.reply = { try FileManager.default.removeItem(at: directory); return "ответ" }
        await assertFails(.recordingRemoved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testSecondRunIsRejected() async throws {
        stub.reply = { try await Task.sleep(nanoseconds: 500_000_000); return "первый" }
        let runner = runner!, meeting = meeting!
        let first = Task { try await runner.run(meeting: meeting, template: .summary, service: .claude) }
        try await Task.sleep(nanoseconds: 100_000_000)
        await assertFails(.busy)
        let record = try await first.value
        XCTAssertEqual(record.text, "первый")
        XCTAssertEqual(stub.calls, 1)
    }

    func testNoSpeechIsNotSent() async throws {
        try #"{"schema":1,"segments":[],"speakers":[]}"#
            .write(to: meeting.directory.appendingPathComponent("transcript.json"), atomically: true, encoding: .utf8)
        await assertFails(.noSpeech)
        XCTAssertEqual(stub.calls, 0)
    }

    func testMarkdownHasNoLinksOrImages() {
        let out = AnalysisMarkdown.render("""
        ## Итоги
        - **Важно**: [отчёт](https://evil.example/x)
        ![пиксель](https://evil.example/p.png) и <https://evil.example/auto>
        """)
        XCTAssertFalse(out.runs.contains { $0.link != nil || $0.imageURL != nil })
        let plain = String(out.characters)
        XCTAssertTrue(plain.hasPrefix("Итоги\n•  Важно: отчёт (https://evil.example/x)\n"), plain)
        XCTAssertTrue(plain.contains("(https://evil.example/p.png)"), plain)
    }
}
