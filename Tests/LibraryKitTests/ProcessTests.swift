import XCTest
@testable import LibraryKit

final class ProgressTests: XCTestCase {
    func testParserHandlesSplitChunksGarbageAndForeignSchema() {
        var p = ProgressParser()
        let l1 = #"{"schema":1,"at":"2026-12-16T09:00:04Z","stage":"transcribe-mic","status":"running","fraction":0.25,"error":null}"# + "\n"
        let l2 = #"{"schema":1,"at":"2026-12-16T09:00:05Z","stage":null,"status":"failed","fraction":null,"error":{"code":"io","message":"Диск"}}"# + "\n"
        let bytes = Data((l1 + "мусор\n" + #"{"schema":2,"status":"x"}"# + "\n" + l2).utf8)
        var events: [ProgressEvent] = []
        for chunk in stride(from: 0, to: bytes.count, by: 7) { events += p.feed(bytes[chunk..<min(bytes.count, chunk + 7)]) }
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].stage, "transcribe-mic"); XCTAssertEqual(events[0].fraction, 0.25)
        XCTAssertTrue(events[1].isFinal); XCTAssertEqual(events[1].errorMessage, "Диск"); XCTAssertEqual(events[1].errorCode, "io")
    }

    func testFractionIsClamped() {
        XCTAssertEqual(ProgressParser.parse(Data(#"{"schema":1,"stage":"x","status":"running","fraction":7}"#.utf8))?.fraction, 1)
    }

    func testExitCodeMeaning() {
        XCTAssertEqual(ProcessRunner.meaning(0), .succeeded); XCTAssertEqual(ProcessRunner.meaning(69), .modelMissing)
        XCTAssertEqual(ProcessRunner.meaning(75), .busy); XCTAssertEqual(ProcessRunner.meaning(130), .cancelled)
        XCTAssertEqual(ProcessRunner.meaning(143), .interrupted); XCTAssertEqual(ProcessRunner.meaning(1), .failed)
    }

    func testArguments() {
        let d = URL(fileURLWithPath: "/r/20261216-120000-aaaa")
        XCTAssertEqual(ProcessRunner.arguments(directory: d, fromStage: nil), ["--process", d.path])
        XCTAssertEqual(ProcessRunner.arguments(directory: d, fromStage: "identify"), ["--process", d.path, "--from-stage", "identify"])
    }
}

final class RunnerTests: XCTestCase {
    var root: URL!
    override func setUp() { root = Fixtures.tempDir() }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func script(_ body: String) -> URL {
        let url = root.appendingPathComponent("fake-\(UUID().uuidString).sh")
        try! ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o755)
        return url
    }

    func run(_ runner: ProcessRunner, start: () -> ProcessRunner.StartResult) -> (ProcessRunner.StartResult, [ProgressEvent], ProcessRunner.Outcome?) {
        var events: [ProgressEvent] = []; var outcome: ProcessRunner.Outcome?
        let done = expectation(description: "exit"); done.isInverted = false
        runner.onEvent = { events.append($0) }
        runner.onExit = { outcome = $0; done.fulfill() }
        let r = start()
        if r == .started { wait(for: [done], timeout: 10) } else { done.fulfill(); wait(for: [done], timeout: 1) }
        return (r, events, outcome)
    }

    func testProgressAndSuccess() {
        let exe = script(#"echo "$@" > "\#(root.path)/args"; echo '{"schema":1,"stage":"transcribe-mic","status":"running","fraction":0.5,"error":null}'; echo '{"schema":1,"stage":null,"status":"succeeded","fraction":1,"error":null}'; exit 0"#)
        let dir = Fixtures.recording(in: root, id: "20261216-120000-aaaa")
        let runner = ProcessRunner(executable: exe)
        let (r, events, out) = run(runner) { runner.startProcessing(directory: dir, fromStage: "identify") }
        XCTAssertEqual(r, .started); XCTAssertEqual(events.map(\.status), ["running", "succeeded"])
        XCTAssertEqual(out?.meaning, .succeeded); XCTAssertEqual(out?.lastEvent?.isFinal, true)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("args")).trimmingCharacters(in: .whitespacesAndNewlines),
                       "--process \(dir.path) --from-stage identify")
        XCTAssertFalse(runner.isRunning)
    }

    func testModelMissingExit() {
        let exe = script("exit 69")
        let runner = ProcessRunner(executable: exe)
        let (_, _, out) = run(runner) { runner.startProcessing(directory: Fixtures.recording(in: root, id: "20261216-120000-aaaa"), fromStage: nil) }
        XCTAssertEqual(out?.meaning, .modelMissing)
    }

    func testCancelSendsSIGINT() {
        let exe = script(#"trap 'echo "{\"schema\":1,\"stage\":null,\"status\":\"cancelled\",\"fraction\":null,\"error\":null}"; exit 130' INT; echo '{"schema":1,"stage":"diarize","status":"running","fraction":0.1,"error":null}'; while true; do sleep 0.05; done"#)
        let dir = Fixtures.recording(in: root, id: "20261216-120000-aaaa")
        let runner = ProcessRunner(executable: exe)
        let running = expectation(description: "first event")
        var fired = false
        var events: [ProgressEvent] = []; var outcome: ProcessRunner.Outcome?
        let done = expectation(description: "exit")
        runner.onEvent = { events.append($0); if !fired { fired = true; running.fulfill() } }
        runner.onExit = { outcome = $0; done.fulfill() }
        XCTAssertEqual(runner.startProcessing(directory: dir, fromStage: nil), .started)
        wait(for: [running], timeout: 10)
        XCTAssertEqual(runner.startProcessing(directory: dir, fromStage: nil), .alreadyRunning)
        runner.cancel()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(outcome?.meaning, .cancelled); XCTAssertTrue(outcome!.cancelled)
        XCTAssertEqual(events.last?.status, "cancelled")
    }

    func testBusyLockPreventsSecondProcessing() {
        let dir = Fixtures.recording(in: root, id: "20261216-120000-aaaa")
        let fd = open(dir.appendingPathComponent(".processing.lock").path, O_CREAT | O_RDWR, 0o600)
        flock(fd, LOCK_EX | LOCK_NB); defer { close(fd) }
        let runner = ProcessRunner(executable: script("exit 0"))
        XCTAssertEqual(runner.startProcessing(directory: dir, fromStage: nil), .busy)
        XCTAssertFalse(runner.isRunning)
    }

    func testInstallModelArgumentsAndMissingExecutable() {
        let exe = script(#"echo "$@" > "\#(root.path)/args"; exit 0"#)
        let runner = ProcessRunner(executable: exe)
        let (r, _, out) = run(runner) { runner.installModel(ModelRef("community-1")) }
        XCTAssertEqual(r, .started); XCTAssertEqual(out?.meaning, .succeeded)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("args")).trimmingCharacters(in: .whitespacesAndNewlines), "--install-model community-1")
        let broken = ProcessRunner(executable: root.appendingPathComponent("нет-такого"))
        if case .failed = broken.installModel(ModelRef("community-1")) {} else { XCTFail() }
    }

    func testModelCommandArguments() {
        let exe = script(#"echo "$@" > "\#(root.path)/args"; exit 0"#)
        let runner = ProcessRunner(executable: exe)
        func args() -> String {
            (try? String(contentsOf: root.appendingPathComponent("args")).trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
        }
        let rev = "0f63a78-06f233f"
        var (r, _, out) = run(runner) { runner.installModel(ModelRef("large-v3-turbo"), revision: rev) }
        XCTAssertEqual(r, .started); XCTAssertEqual(out?.meaning, .succeeded)
        XCTAssertEqual(args(), "--install-model large-v3-turbo --revision \(rev)")
        (r, _, out) = run(runner) { runner.installModel(ModelRef("large-v3-turbo")) }
        XCTAssertEqual(r, .started)
        XCTAssertEqual(args(), "--install-model large-v3-turbo")
        (r, _, out) = run(runner) { runner.checkModels() }
        XCTAssertEqual(r, .started); XCTAssertEqual(out?.meaning, .succeeded)
        XCTAssertEqual(args(), "--check-models")
        (r, _, out) = run(runner) { runner.removeModel(ModelRef("community-1"), revision: "abc1234") }
        XCTAssertEqual(r, .started); XCTAssertEqual(out?.meaning, .succeeded)
        XCTAssertEqual(args(), "--remove-model community-1 abc1234")
    }

    func testModelCommandsShareOneRunner() {
        let runner = ProcessRunner(executable: script("sleep 0.3; exit 0"))
        let done = expectation(description: "exit")
        runner.onExit = { _ in done.fulfill() }
        XCTAssertEqual(runner.checkModels(), .started)
        XCTAssertEqual(runner.installModel(ModelRef("large-v3-turbo"), revision: nil), .alreadyRunning)
        XCTAssertEqual(runner.removeModel(ModelRef("community-1"), revision: "x"), .alreadyRunning)
        XCTAssertEqual(runner.startProcessing(directory: Fixtures.recording(in: root, id: "20261216-120000-aaaa"), fromStage: nil), .alreadyRunning)
        wait(for: [done], timeout: 10)
    }

    func testCheckModelsProgressAndBusyRemove() {
        let exe = script(#"echo '{"schema":1,"stage":"check-models","status":"running","fraction":0.5,"error":null}'; echo '{"schema":1,"stage":null,"status":"succeeded","fraction":1,"error":null}'; exit 0"#)
        let runner = ProcessRunner(executable: exe)
        let (r, events, out) = run(runner) { runner.checkModels() }
        XCTAssertEqual(r, .started)
        XCTAssertEqual(events.map(\.stage), ["check-models", nil])
        XCTAssertEqual(out?.meaning, .succeeded)
        // model_busy: комплект занят обработкой
        let busy = ProcessRunner(executable: script("exit 75"))
        let (_, _, out2) = run(busy) { busy.removeModel(ModelRef("community-1"), revision: "x") }
        XCTAssertEqual(out2?.meaning, .busy)
    }

    func testModelStoreDetection() throws {
        let m = ModelRef("large-v3-turbo")
        XCTAssertFalse(ModelStore.isInstalled(m, root: root))
        let rev = root.appendingPathComponent("models/whisperkit/large-v3-turbo/rev1", isDirectory: true)
        try FileManager.default.createDirectory(at: rev, withIntermediateDirectories: true)
        XCTAssertFalse(ModelStore.isInstalled(m, root: root), "каталог без inventory.json — не комплект")
        try "{}".write(to: rev.appendingPathComponent("inventory.json"), atomically: true, encoding: .utf8)
        XCTAssertTrue(ModelStore.isInstalled(m, root: root))
    }
}

final class MonitorTests: XCTestCase {
    func testChangedDirectoryParsing() {
        let roots = ["/r"]
        let id = "20261216-120000-aaaa"
        let paths = ["/r/\(id)/processing.json", "/r/\(id)/.processing/x.json", "/r/\(id)/.processing.lock", "/r/\(id)/upload.json",
                     "/r/junk/processing.json", "/other/\(id)/processing.json", "/r/\(id)", "/r"]
        XCTAssertEqual(FolderMonitor.changedDirectories(paths, roots: roots), [URL(fileURLWithPath: "/r/\(id)", isDirectory: true)])
        XCTAssertTrue(FolderMonitor.changedDirectories(["/r/\(id)/.processing/a"], roots: roots).isEmpty)
    }

    func testRealFileEventArrivesWithoutPolling() throws {
        let root = Fixtures.tempDir(); defer { try? FileManager.default.removeItem(at: root) }
        let dir = Fixtures.recording(in: root, id: "20261216-120000-aaaa")
        let monitor = FolderMonitor()
        let got = expectation(description: "event")
        got.assertForOverFulfill = false
        monitor.start(folders: [root], latency: 0.1) { dirs in if dirs.contains(where: { $0.lastPathComponent == dir.lastPathComponent }) { got.fulfill() } }
        Thread.sleep(forTimeInterval: 0.3)
        try Fixtures.allDone.write(to: dir.appendingPathComponent("processing.json"), atomically: true, encoding: .utf8)
        wait(for: [got], timeout: 5)
        monitor.stop()
    }
}

final class PlayerLogicTests: XCTestCase {
    func testClamps() {
        XCTAssertEqual(DualPlayer.clampTime(-3, duration: 10), 0); XCTAssertEqual(DualPlayer.clampTime(30, duration: 10), 10)
        XCTAssertEqual(DualPlayer.clampTime(.nan, duration: 10), 0); XCTAssertEqual(DualPlayer.clampTime(4, duration: 0), 4)
        XCTAssertEqual(DualPlayer.clampRate(0.5), 1); XCTAssertEqual(DualPlayer.clampRate(3), 2); XCTAssertEqual(DualPlayer.clampRate(1.5), 1.5)
        XCTAssertEqual(DualPlayer.clampVolume(2), 1); XCTAssertEqual(DualPlayer.clampVolume(-1), 0)
    }
    func testFormatting() {
        XCTAssertEqual(Formatting.clock(65), "1:05"); XCTAssertEqual(Formatting.clock(3725), "1:02:05"); XCTAssertEqual(Formatting.clock(-1), "0:00")
        XCTAssertEqual(Formatting.duration(90), "2 мин"); XCTAssertEqual(Formatting.duration(5400), "1 ч 30 мин")
    }
}

final class StatusTextTests: XCTestCase {
    func testLabelsAndBanners() {
        XCTAssertEqual(ProcessingStatus.ready.label, "Готово"); XCTAssertNil(ProcessingStatus.ready.banner(hasTranscript: true))
        XCTAssertEqual(ProcessingStatus.running(stage: "diarize", fraction: 0.4).label, "Идёт: разделение собеседников, 40 %")
        XCTAssertTrue(ProcessingStatus.failed("Диск").banner(hasTranscript: true)!.contains("прежняя расшифровка"))
        XCTAssertFalse(ProcessingStatus.failed("Диск").banner(hasTranscript: false)!.contains("прежняя"))
        XCTAssertTrue(ProcessingStatus.waitingModel([ModelRef("community-1")]).banner(hasTranscript: false)!.contains("Разделение собеседников"))
        XCTAssertEqual(ProcessingStatus.noSpeech.label, "Речь не распознана")
        XCTAssertEqual(ProcessingStatus.cancelled.tone, .warning)
        XCTAssertEqual(ModelRef("large-v3-turbo").sizeText, "около 0,6 ГБ")
    }

    func testProcessFinderParsesPs() {
        let dir = URL(fileURLWithPath: "/Users/me/Rec/20261216-120000-aaaa")
        let ps = """
          101 /Applications/CallRecorder.app/Contents/MacOS/CallRecorder --process /Users/me/Rec/20261216-120000-aaaa
          102 /Applications/CallRecorder.app/Contents/MacOS/CallRecorder --process /Users/me/Rec/20261216-120000-aaaa --from-stage identify
          103 /Applications/CallRecorder.app/Contents/MacOS/CallRecorder --process /Users/me/Rec/20261216-120000-aaaab
          104 vim /Users/me/Rec/20261216-120000-aaaa
        """
        XCTAssertEqual(ProcessFinder.pids(in: ps, directory: dir), [101, 102])
    }
}
