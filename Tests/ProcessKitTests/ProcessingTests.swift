import Foundation
import ProcessingLock
import ProcessingScheduler
import SpeakerTimelineTypes
import XCTest
@testable import ProcessKit

final class ProcessingTests: XCTestCase {
    private final class Backend: ProcessingBackend {
        var diarizer = false
        var fail = false
        var calls: [String] = []
        var activeRevision = "pinned"
        func installed(_ id: ModelID, revision: String?) throws -> ModelVersion {
            if id == .diarizer && !diarizer { throw ProcessingIssue("model_missing", "Модель не установлена.") }
            return ModelVersion(engine: id.engine, engineVersion: "1", id: id, revision: revision ?? activeRevision)
        }
        func install(_ id: ModelID, revision: String?, report: RunControl) async throws {
            calls.append(id.rawValue)
            report.progress(0.5)
        }
        func checkModels(report: RunControl) async throws { calls.append("check") }
        func removeModel(_ id: ModelID, revision: String, report: RunControl) throws { calls.append("remove") }
        func transcribe(_ file: URL, track: Track, duration: Double, model: ModelVersion,
                        report: RunControl) async throws -> TrackTranscript {
            calls.append(track.rawValue)
            if fail { throw ProcessingIssue("test_error", "Сбой импорта.") }
            let start: Double = track == .mic ? 1 : 3
            return TrackTranscript(language: "ru", segments: [TranscriptSegment(id: track.rawValue, start: start,
                end: start + 1, track: track, text: "Реплика \(track.rawValue)")], speech: [.init(start, start + 1)])
        }
        func diarize(_ file: URL, duration: Double, model: ModelVersion, report: RunControl) async throws -> DiarizationCheckpoint {
            calls.append("diarize")
            return DiarizationCheckpoint(
                clusters: [TranscriptSpeaker(id: "cluster-\(calls.count)", track: .system, intervals: [.init(2, 5)])],
                model: model)
        }
    }

    private func recording() throws -> URL {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("process-kit-" + UUID().uuidString)
        let directory = sandbox.appendingPathComponent("recording")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: sandbox) }
        let capture = #"{"status":"finalized","started_at":"2026-12-16T12:00:00.500+03:00","sample_rate":48000,"frames":480000}"#
        try Data(capture.utf8).write(to: directory.appendingPathComponent("capture.json"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("meta.json"))
        for track in [Track.mic, .system] { try Data([1]).write(to: directory.appendingPathComponent(track.rawValue + ".m4a")) }
        return directory
    }

    private func invoke(_ backend: Backend, at directory: URL, flags: [String] = [],
                        check: @escaping () throws -> Void = {}) async -> Int32 {
        await ProcessingCommand(backend: backend, check: check, emit: { _ in }).run(
            ProcessingInvocation(arguments: ["--process", directory.path] + flags, root: directory, ownerName: nil))
    }

    func testBlockedResumeAndMarkdownRecovery() async throws {
        let backend = Backend()
        let dir = try recording()
        let blocked = await invoke(backend, at: dir)
        XCTAssertEqual(blocked, 69)
        let state = try XCTUnwrap(ProcessingCommand.readState(in: dir))
        XCTAssertEqual(state[.transcribeMic].attempts, 1)
        XCTAssertEqual(state[.transcribeSystem].models["asr"]?.revision, "pinned")
        XCTAssertEqual(state[.diarize].attempts, 0)
        XCTAssertEqual(state[.diarize].status, .blocked)

        backend.diarizer = true
        let resumed = await invoke(backend, at: dir)
        XCTAssertEqual(resumed, 0)
        XCTAssertEqual(backend.calls, ["mic", "system", "diarize"])

        let markdown = dir.appendingPathComponent("transcript.md")
        try Data("устарело".utf8).write(to: markdown)
        let recovered = await invoke(backend, at: dir)
        XCTAssertEqual(recovered, 0)
        XCTAssertEqual(backend.calls, ["mic", "system", "diarize"])
        XCTAssertTrue(try String(contentsOf: markdown, encoding: .utf8).contains("[00:00:03.000] **Собеседник 1**"))
        let data = try Data(contentsOf: dir.appendingPathComponent("transcript.json"))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"person_id\":null"))
    }

    func testSystemTrackKeepsMicRevisionAfterActiveVersionChanges() async throws {
        let backend = Backend()
        backend.diarizer = true
        let directory = try recording()
        let first = await invoke(backend, at: directory)
        XCTAssertEqual(first, 0)
        backend.activeRevision = "new"
        let second = await invoke(backend, at: directory, flags: ["--from-stage", "transcribe-system"])
        XCTAssertEqual(second, 0)
        let state = try XCTUnwrap(ProcessingCommand.readState(in: directory))
        XCTAssertEqual(state[.transcribeMic].models["asr"]?.revision, "pinned")
        XCTAssertEqual(state[.transcribeSystem].models["asr"]?.revision, "pinned")
    }

    func testCrashRetryLeavesPreviousTranscriptReadable() async throws {
        let backend = Backend()
        backend.diarizer = true
        let dir = try recording()
        let initial = await invoke(backend, at: dir)
        XCTAssertEqual(initial, 0)
        let json = dir.appendingPathComponent("transcript.json")
        let first = try Data(contentsOf: json)
        var state = try XCTUnwrap(ProcessingCommand.readState(in: dir))
        state[.transcribeSystem].status = .running
        try ProcessingJSON.write(state, to: dir.appendingPathComponent("processing.json"))
        backend.fail = true
        let failed = await invoke(backend, at: dir)
        XCTAssertEqual(failed, 1)
        XCTAssertEqual(try Data(contentsOf: json), first)
        XCTAssertEqual(try ProcessingCommand.readState(in: dir)?[.transcribeSystem].status, .failed)
        backend.fail = false
        let resumed = await invoke(backend, at: dir)
        XCTAssertEqual(resumed, 0)
        XCTAssertEqual(backend.calls, ["mic", "system", "diarize", "system", "system", "diarize"])
        XCTAssertEqual(try ProcessingCommand.readState(in: dir)?[.transcribeSystem].attempts, 3)
    }

    func testManualCorrectionSurvivesItsClusterAndRemainsAfterDiarization() async throws {
        let backend = Backend()
        backend.diarizer = true
        let dir = try recording()
        let initial = await invoke(backend, at: dir)
        XCTAssertEqual(initial, 0)
        let url = dir.appendingPathComponent("transcript.json")
        let published = try ProcessingJSON.read(Transcript.self, from: url)
        let speaker = try XCTUnwrap(published.speakers.first { $0.track == .system })
        let override = SpeakerOverrides(overrides: [.init(speakerId: speaker.id, name: "Анна", personId: "user-1",
                                                         intervals: speaker.intervals)])
        let edits = dir.appendingPathComponent("speaker-overrides.json")
        try ProcessingJSON.write(override, to: edits)
        let original = try Data(contentsOf: edits)
        let identified = await invoke(backend, at: dir, flags: ["--from-stage", "identify"])
        XCTAssertEqual(identified, 0)
        let named = try XCTUnwrap(ProcessingJSON.read(Transcript.self, from: url).speakers.first { $0.id == speaker.id })
        XCTAssertEqual(named.source, .manual)
        XCTAssertEqual(named.personId, "user-1")
        let diarized = await invoke(backend, at: dir, flags: ["--from-stage", "diarize"])
        XCTAssertEqual(diarized, 0)
        XCTAssertEqual(try Data(contentsOf: edits), original)
        XCTAssertFalse(try ProcessingJSON.read(Transcript.self, from: url).speakers.contains { $0.id == speaker.id })
    }

    func testBusyAliasesAndCancellation() async throws {
        let backend = Backend()
        let dir = try recording()
        let alias = dir.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: dir)
        do {
            let lock = try RecordingProcessingLock(directory: dir)
            let busy = await invoke(backend, at: alias)
            XCTAssertEqual(busy, 75)
            withExtendedLifetime(lock) {}
        }
        let cancelled = await invoke(backend, at: dir, check: { throw ProcessingStop.cancel })
        XCTAssertEqual(cancelled, 130)
        let state = try XCTUnwrap(ProcessingCommand.readState(in: dir))
        XCTAssertEqual(state[.transcribeMic].status, .cancelled)
        XCTAssertEqual(state[.transcribeMic].attempts, 0)
        let paused = await invoke(backend, at: dir, check: { throw ProcessingStop.pause })
        XCTAssertEqual(paused, 143)
        XCTAssertEqual(try ProcessingCommand.readState(in: dir)?[.transcribeMic].status, .pending)
    }

    func testInstallationReportsInProgressAndNeverProcesses() async throws {
        let dir = try recording()
        let backend = Backend()
        var progress: [ProcessingProgress] = []
        let command = ProcessingCommand(backend: backend, emit: { progress.append($0) })
        let result = await command.run(.init(arguments: ["--install-model", "large-v3"], root: dir, ownerName: nil))
        XCTAssertEqual(result, 0)
        XCTAssertEqual(backend.calls, ["large-v3"])
        XCTAssertEqual(progress.map(\.stage), ["install-model", "install-model", "install-model", nil])
        for event in progress {
            let emitted = try ProcessingJSON.encode(event)
            XCTAssertEqual(try ProcessingJSON.decode(ProcessingProgress.self, from: emitted).schema, 1)
        }
    }

    func testModelCommandValidationAndJSONLines() async throws {
        let root = try recording()
        let backend = Backend()
        let id = "openai_whisper-large-v4_626MB"
        let revision = ModelPackages.whisperSHA + "-" + ModelPackages.tokenizerSHA
        let examples: [(args: [String], code: Int32, issue: String?)] = [
            (["--install-model", id], 64, "usage"),
            (["--install-model", "../large-v3", "--revision", revision], 64, "usage"),
            (["--install-model", id, "--revision", "../" + revision], 64, "usage"),
            (["--install-model", id, "--revision", revision], 0, nil),
            (["--check-models", "extra"], 64, "usage"),
            (["--check-models"], 0, nil),
            (["--remove-model", id, "../"], 64, "usage"),
            (["--remove-model", id, revision], 0, nil),
        ]
        for example in examples {
            var progress: [ProcessingProgress] = []
            let command = ProcessingCommand(backend: backend, emit: { progress.append($0) })
            let code = await command.run(.init(arguments: example.args, root: root, ownerName: nil))
            XCTAssertEqual(code, example.code)
            XCTAssertEqual(progress.first?.stage, String(example.args[0].dropFirst(2)))
            XCTAssertNil(progress.last?.stage)
            XCTAssertEqual(progress.last?.error?.code, example.issue)
        }
        XCTAssertEqual(backend.calls, [id, "check", "remove"])
    }

    func testQueueWaitsForPolicyAndInstalledModel() async throws {
        let directory = try recording()
        let marker = directory.appendingPathComponent("started")
        let queue = ProcessingQueue(executable: try worker(in: directory), root: directory, automaticStart: .distantPast)
        defer { queue.stop() }
        queue.update(folder: directory.deletingLastPathComponent(), allowed: true)
        queue.enqueue(directory)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        queue.update(folder: directory.deletingLastPathComponent(), allowed: false)
        let models = directory.appendingPathComponent("models/whisperkit/large-v3-turbo")
        try publishModel(in: models)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        queue.update(folder: directory.deletingLastPathComponent(), allowed: true, rescan: true)
        let limit = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < limit {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testRequestedRecordingIsProcessedWhateverItsDate() async throws {
        let directory = try recording()
        let marker = directory.appendingPathComponent("started")
        try publishModel(in: directory.appendingPathComponent("models/whisperkit/large-v3-turbo"))
        let queue = ProcessingQueue(executable: try worker(in: directory), root: directory, automaticStart: .distantFuture)
        defer { queue.stop() }
        queue.update(folder: directory.deletingLastPathComponent(), allowed: true)
        queue.enqueue(directory)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertNil(try ProcessingCommand.readState(in: directory))

        queue.enqueue(directory, requested: true)
        let launched = await appeared(marker)
        XCTAssertTrue(launched)
        XCTAssertNotNil(try ProcessingCommand.readState(in: directory))
    }

    func testPrepareKeepsExistingState() throws {
        let directory = try recording()
        var state = ProcessingState()
        state[.transcribeMic].status = .failed
        state.revision = 7
        try ProcessingJSON.write(state, to: directory.appendingPathComponent("processing.json"))
        try ProcessingCommand.prepare(directory)
        XCTAssertEqual(try ProcessingCommand.readState(in: directory)?.revision, 7)
    }

    func testQueueWakesOnModelPublication() async throws {
        let directory = try recording()
        let marker = directory.appendingPathComponent("started")
        let queue = ProcessingQueue(executable: try worker(in: directory), root: directory,
                                    automaticStart: .distantPast)
        defer { queue.stop() }
        queue.update(folder: directory.deletingLastPathComponent(), allowed: true)
        let models = directory.appendingPathComponent("models/whisperkit/large-v3-turbo")
        let watching = await appeared(models)
        XCTAssertTrue(watching)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        try publishModel(in: models)
        let launched = await appeared(marker)
        XCTAssertTrue(launched)
    }

    func testQueueSkipsOlderUntouchedRecordingsButResumesExistingState() async throws {
        let old = try recording()
        let unfinished = try recording()
        let fresh = try recording()
        let root = old.deletingLastPathComponent()
        let cutoff = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-16T09:00:01Z"))
        var state = ProcessingState()
        state[.transcribeMic].status = .running
        state[.transcribeMic].attempts = 1
        try ProcessingJSON.write(state, to: unfinished.appendingPathComponent("processing.json"))
        try FileManager.default.removeItem(at: unfinished.appendingPathComponent("meta.json"))
        let manifest = #"{"status":"finalized","started_at":"2026-12-16T12:00:01.100+03:00","sample_rate":48000,"frames":480000}"#
        try Data(manifest.utf8).write(to: fresh.appendingPathComponent("capture.json"))
        try publishModel(in: root.appendingPathComponent("models/whisperkit/large-v3-turbo"))
        let queue = ProcessingQueue(executable: try worker(in: root), root: root, automaticStart: cutoff)
        defer { queue.stop() }
        queue.update(folder: old.deletingLastPathComponent(), previous: unfinished.deletingLastPathComponent(), allowed: true)
        queue.enqueue(fresh)
        let resumed = await appeared(unfinished.appendingPathComponent("started"))
        let startedFresh = await appeared(fresh.appendingPathComponent("started"))
        XCTAssertTrue(resumed)
        XCTAssertTrue(startedFresh)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.appendingPathComponent("started").path))
        let explicitlyProcessed = await invoke(Backend(), at: old)
        XCTAssertEqual(explicitlyProcessed, 69) // CLI дошёл до диаризации без проверки даты.
        XCTAssertEqual(try ProcessingCommand.readState(in: old)?[.transcribeMic].status, .succeeded)
    }

    private func worker(in directory: URL) throws -> URL {
        let executable = directory.appendingPathComponent("worker")
        try Data("#!/bin/sh\n/usr/bin/touch \"$2/started\"\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    private func publishModel(in models: URL) throws {
        let id = try XCTUnwrap(ModelID(rawValue: models.lastPathComponent))
        let revision = ModelPackages.bundled(id) ?? ModelPackages.whisperSHA + "-" + ModelPackages.tokenizerSHA
        let version = try XCTUnwrap(ModelPackages.version(id, revision))
        let temporary = models.appendingPathComponent(".install")
        try writeTestModel(version, at: temporary)
        try FileManager.default.moveItem(at: temporary, to: models.appendingPathComponent(revision))
    }

    func testQueueWatchesSelectedNewModelAndKeepsItsChoice() async throws {
        let directory = try recording()
        let marker = directory.appendingPathComponent("started")
        let disk = ModelDisk(root: directory)
        let chosen = try XCTUnwrap(ModelID(rawValue: "openai_whisper-large-v4_626MB"))
        try disk.create(disk.directory)
        let settings = disk.directory.appendingPathComponent("settings.json")
        try Data(#"{"schema":1,"asr_model":"openai_whisper-large-v4_626MB"}"#.utf8).write(to: settings)
        let queue = ProcessingQueue(executable: try worker(in: directory), root: directory, automaticStart: .distantPast)
        defer { queue.stop() }
        queue.update(folder: directory.deletingLastPathComponent(), allowed: true)
        let watched = await appeared(disk.parent(chosen))
        XCTAssertTrue(watched)
        try FileManager.default.removeItem(at: settings)
        try publishModel(in: disk.parent(.turbo))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        try publishModel(in: disk.parent(chosen))
        let launched = await appeared(marker)
        XCTAssertTrue(launched)
        XCTAssertEqual(try ProcessingCommand.readState(in: directory)?.asrModel, chosen)
    }

    func testSettingsForNewAndFullReprocessingWithExplicitOverride() async throws {
        let backend = Backend()
        backend.diarizer = true
        let directory = try recording()
        let disk = ModelDisk(root: directory)
        try disk.create(disk.directory)
        let settings = disk.directory.appendingPathComponent("settings.json")
        let newID = "openai_whisper-large-v4_626MB"
        try Data(#"{"schema":1,"asr_model":"openai_whisper-large-v4_626MB"}"#.utf8).write(to: settings)
        var code = await invoke(backend, at: directory)
        XCTAssertEqual(code, 0)
        XCTAssertEqual(try ProcessingCommand.readState(in: directory)?.asrModel.rawValue, newID)
        try Data().write(to: settings)
        code = await invoke(backend, at: directory, flags: ["--from-stage", "identify"])
        XCTAssertEqual(code, 0)
        XCTAssertEqual(try ProcessingCommand.readState(in: directory)?.asrModel.rawValue, newID)
        code = await invoke(backend, at: directory, flags: ["--from-stage", "transcribe-mic"])
        XCTAssertEqual(code, 0)
        XCTAssertEqual(try ProcessingCommand.readState(in: directory)?.asrModel, .turbo)
        code = await invoke(backend, at: directory, flags: ["--model", "large-v3", "--from-stage", "transcribe-mic"])
        XCTAssertEqual(code, 0)
        XCTAssertEqual(try ProcessingCommand.readState(in: directory)?.asrModel, .large)
    }

    private func appeared(_ url: URL) async -> Bool {
        let limit = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: url.path), Date() < limit {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func testWordSplittingScreenUniquenessAndEcho() {
        let words = [
            TranscriptWord(text: "Первый", start: 1, end: 1.8, confidence: 1),
            TranscriptWord(text: " да", start: 1.8, end: 2, confidence: 1),
            TranscriptWord(text: " говорит.", start: 2, end: 3, confidence: 1),
            TranscriptWord(text: " Второй.", start: 3, end: 4, confidence: 1),
        ]
        let system = TranscriptSegment(id: "sys", start: 1, end: 4, track: .system, text: "Первый да говорит. Второй.", words: words)
        let echo = TranscriptSegment(id: "echo", start: 1, end: 4, track: .mic, text: system.text)
        let spoken = TranscriptSegment(id: "spoken", start: 5, end: 6, track: .mic, text: "Продолжение следует...")
        let artifact = TranscriptSegment(id: "silence", start: 7, end: 8, track: .mic, text: spoken.text)
        let mic = TranscriptBuilder.filter(.init(language: "ru", segments: [echo, spoken, artifact], speech: [.init(1, 4), .init(5, 6)]))
        let clusters = [
            TranscriptSpeaker(id: "a", track: .system, intervals: [.init(1, 1.8), .init(2, 3)]),
            TranscriptSpeaker(id: "b", track: .system, intervals: [.init(1.8, 2), .init(3, 4)]),
        ]
        let result = TranscriptBuilder.build(mic: mic, system: .init(language: "ru", segments: [system], speech: [.init(1, 4)]),
            clusters: clusters, screen: [.init(t: 1, name: "Анна", conf: 0.9, reason: "")],
            ownerName: nil, overrides: .init(overrides: []))
        XCTAssertEqual(result.segments.map(\.id), ["sys~1", "sys~2", "spoken"])
        XCTAssertEqual(result.segments.map(\.speakerId), ["a", "b", "owner"])
        XCTAssertEqual(result.segments.first?.text, "Первый да говорит.")
        XCTAssertEqual(result.speakers.filter { $0.name == "Анна" }.count, 1)
        XCTAssertEqual(result.speakers.first?.intervals, [.init(5, 6)])
    }
    func testFiltersRealPhantomTailsButKeepsIndependentSpeech() {
        let segments = [
            fragment("previous", .system, [("ноябрь.", 366.26, 366.66)]),
            fragment("phantom", .system, [("Продолжение", 366.31, 367.15), (" следует...", 367.15, 368.03)]),
            fragment("other-phantom", .system, [("Продолжение", 726.65, 727.60), (" следует...", 727.60, 728.53)]),
            fragment("real", .system, [("Продолжение", 69.86, 70.62), (" следует", 70.62, 71.12),
                                        (" на встрече в пятницу", 71.12, 72.34)]),
            fragment("standalone", .system, [("Продолжение", 80.00, 80.5), (" следует.", 80.5, 81.0)]),
            fragment("already-spoken", .system, [("начали обсуждать", 99.8, 100.8)]),
            fragment("borrowed", .system, [("Продолжение", 100.0, 100.5), (" следует...", 100.5, 101.0)]),
        ]
        let speech: [SpeechInterval] = [.init(363.95, 366.70), .init(724.15, 726.85), .init(69.86, 72.34),
                                        .init(80.0, 81.0), .init(99.8, 100.85)]
        let result = TranscriptBuilder.filter(.init(language: "ru", segments: segments, speech: speech))
        XCTAssertEqual(result.segments.map(\.id), ["previous", "real", "standalone", "already-spoken"])
    }

    func testFiltersCompressedTextWithoutDroppingShortReplies() {
        let compressed = TranscriptSegment(id: "phantom", start: 433.02, end: 433.04, track: .mic,
            text: "Продолжение следует...",
            words: [TranscriptWord(text: " следует", start: 433.02, end: 433.04, confidence: nil)])
        let neighbor = fragment("neighbor", .mic, [("тогда", 432.83, 433.19), (" и решил.", 433.19, 433.71)])
        let short = [
            fragment("yes", .mic, [("да", 433.04, 433.06)]),
            fragment("yeah", .mic, [("ага", 434.00, 434.04)]),
            fragment("uh-huh", .mic, [("угу", 435.00, 435.04)]),
        ]
        let fast = fragment("fast", .mic, [("продажи", 438.00, 438.12)])
        let borrowed = fragment("borrowed", .mic, [("продажи", 433.00, 433.12)])
        let impossible = fragment("impossible", .mic, [("окончательно", 437.00, 437.04)])
        let tooManyWords = fragment("word-rate", .mic, [("и я и вы", 439.00, 439.12)])
        let segments = [compressed, neighbor, fast, borrowed, impossible, tooManyWords] + short
        let result = TranscriptBuilder.filter(.init(language: "ru", segments: segments, speech: segments.map(\.interval)))
        XCTAssertEqual(result.segments.map(\.id), ["neighbor", "fast", "yes", "yeah", "uh-huh"])
    }

    func testFiltersRealEchoAcrossWordFormsAndSegmentBoundaries() {
        let mic = [
            fragment("form", .mic, [("пятницу,", 71.85, 72.39), (" тогда", 72.63, 73.03),
                                     (" и", 73.03, 73.19), (" решил.", 73.19, 73.51)]),
            fragment("ending", .mic, [("остаткам.", 1819.96, 1820.34)]),
            fragment("joined", .mic, [("Добрый", 2163.08, 2163.58), (" день,", 2163.58, 2163.84),
                                       (" коллеги.", 2164.38, 2164.70), (" Давайте", 2164.86, 2165.22),
                                       (" начнем.", 2165.22, 2165.92)]),
            fragment("yes", .mic, [("Да.", 41.00, 41.17)]),
            fragment("agree", .mic, [("Согласен.", 41.18, 41.60)]),
        ]
        let system = [
            fragment("original-form", .system, [("пятницу,", 71.80, 72.34), (" тогда", 72.60, 72.98),
                                                 (" и", 72.98, 73.18), (" решим.", 73.18, 73.52)]),
            fragment("original-ending", .system, [("по", 1818.88, 1819.00), (" складским", 1819.00, 1819.64),
                                                   (" остаткам.", 1819.64, 1820.30)]),
            fragment("first", .system, [("Добрый", 2163.20, 2163.54), (" день,", 2163.54, 2163.80),
                                        (" коллеги.", 2164.00, 2164.66)]),
            fragment("second", .system, [("Давайте", 2164.98, 2165.16), (" начнем.", 2165.16, 2165.86)]),
            fragment("yes-other", .system, [("Да,", 40.98, 41.20), (" согласен.", 41.20, 41.62)]),
        ]
        let result = TranscriptBuilder.build(
            mic: .init(language: "ru", segments: mic, speech: mic.map(\.interval)),
            system: .init(language: "ru", segments: system, speech: system.map(\.interval)),
            clusters: [], screen: [], ownerName: nil, overrides: .init(overrides: []))
        XCTAssertEqual(result.segments.filter { $0.track == .mic }.map(\.id), ["yes", "agree"])
    }

    func testAttachesWordsInRealDiarizationGapToTheNeighbor() {
        let fragment = fragment("pause", .system, [("Продолжение", 366.31, 367.15), (" следует...", 367.15, 368.03)])
        let cluster = TranscriptSpeaker(id: "speaker", track: .system, intervals: [.init(366.3, 367.0)])
        // Сплошная VAD-разметка изолирует присоединение слов от фильтра фантомов.
        let result = TranscriptBuilder.build(
            mic: .init(language: "und", segments: [], speech: []),
            system: .init(language: "ru", segments: [fragment], speech: [fragment.interval]),
            clusters: [cluster], screen: [], ownerName: nil, overrides: .init(overrides: []))
        XCTAssertEqual(result.segments.map(\.id), ["pause"])
        XCTAssertEqual(result.segments.first?.speakerId, "speaker")
        XCTAssertEqual(result.segments.first?.text, "Продолжение следует...")
    }

    private func fragment(_ id: String, _ track: Track, _ data: [(String, Double, Double)]) -> TranscriptSegment {
        let words = data.map { TranscriptWord(text: $0.0, start: $0.1, end: $0.2, confidence: nil) }
        return TranscriptSegment(id: id, start: data.first!.1, end: data.last!.2, track: track,
                                 text: words.map(\.text).joined(), words: words)
    }

}
