import XCTest
@testable import CallRecorder

final class FullAppDiagnosticTests: XCTestCase {
    func testDefaultsAndAllComponentCombinations() throws {
        let flags = DiagnosticComponent.allCases
        for mask in 0..<(1 << flags.count) {
            let disabled = flags.enumerated().compactMap { mask & (1 << $0.offset) != 0 ? $0.element : nil }
            let options = try FullAppDiagnosticOptions(arguments: ["--diagnose-app", "/tmp/full-parser"] + disabled.map(\.rawValue))
            XCTAssertEqual(options.disabled, Set(disabled))
            XCTAssertEqual(options.directory.path, "/tmp/full-parser")
            XCTAssertEqual(options.seconds, 8)
            XCTAssertEqual(options.startAfter, 3)
            XCTAssertFalse(options.directCapture)
        }
    }

    func testTimingArgumentsCanBeInterleavedAndStartCanBeImmediate() throws {
        let options = try FullAppDiagnosticOptions(arguments: ["--diagnose-app", "/tmp/full-parser", "--no-sound",
            "--start-after", "0", "--direct-capture", "--no-detector", "--seconds", "1.25"])
        XCTAssertEqual(options.seconds, 1.25)
        XCTAssertEqual(options.startAfter, 0)
        XCTAssertEqual(options.disabled, [.sound, .detector])
        XCTAssertTrue(options.directCapture)
    }

    func testInvalidArgumentsRejected() {
        for args in [[], ["--diagnose-app"], ["--diagnose", "/tmp/test"], ["--diagnose-app", "--gui"]] {
            XCTAssertThrowsError(try FullAppDiagnosticOptions(arguments: args))
        }
        let badTails = [["--seconds"], ["--seconds", "0"], ["--seconds", "nan"], ["--seconds", "inf"],
                        ["--start-after", "-1"], ["--start-after", "NaN"], ["--no-sound", "--no-sound"],
                        ["--start-after", "1", "--start-after", "2"], ["--with-queue"],
                        ["--direct-capture", "--direct-capture"]]
        for tail in badTails {
            XCTAssertThrowsError(try FullAppDiagnosticOptions(arguments: ["--diagnose-app", "/tmp/test"] + tail))
        }
    }

    func testDiagnosticPreferencesHaveNoPersistentDomain() {
        let first = DiagnosticPreferences(values: [Keys.autoRecord: true])
        first.register(defaults: [Keys.autoRecord: false, Keys.startDelay: 4.0, Keys.exclusions: ["one"]])
        XCTAssertTrue(first.bool(forKey: Keys.autoRecord))
        XCTAssertEqual(first.double(forKey: Keys.startDelay), 4)
        XCTAssertEqual(first.stringArray(forKey: Keys.exclusions), ["one"])
        first.set("example", forKey: Keys.s3Bucket)
        first.set(7, forKey: Keys.retentionDays)
        XCTAssertEqual(first.integer(forKey: Keys.retentionDays), 7)
        XCTAssertTrue(first.synchronize())
        let second = DiagnosticPreferences()
        XCTAssertNil(second.string(forKey: Keys.s3Bucket))
        XCTAssertFalse(second.bool(forKey: Keys.autoRecord))
    }

    @MainActor func testNoRecoverySkipsBothDiscoveryAndPendingEnqueue() throws {
        let options = try FullAppDiagnosticOptions(arguments: ["--diagnose-app", "/tmp/not-used", "--no-recovery"])
        let diagnostics = FullAppDiagnostics(options: options)
        let h = try Harness(diagnostics: diagnostics)
        h.unfinishedList = [try h.makeRecording("incomplete", status: "recording")]
        _ = try h.makeRecording("pending", meta: true)
        h.boot()
        XCTAssertTrue(h.queue.started)
        XCTAssertEqual(h.unfinishedCalls, 0)
        XCTAssertTrue(h.recovered.isEmpty)
        XCTAssertTrue(h.queue.enqueued.isEmpty)
        XCTAssertTrue(h.controller.canStartManually)
        h.controller.finishDiagnosticServices()
    }

    @MainActor func testControllerStartCanBeBypassedWithoutBlockingManualRecording() throws {
        let options = try FullAppDiagnosticOptions(arguments: ["--diagnose-app", "/tmp/not-used", "--no-controller-start"])
        let h = try Harness(diagnostics: FullAppDiagnostics(options: options))
        h.controller.allowManualRecordingForDiagnostics()
        XCTAssertTrue(h.controller.canStartManually)
        XCTAssertFalse(h.queue.started)
        XCTAssertEqual(h.unfinishedCalls, 0)
        XCTAssertEqual(h.detector.starts, 0)
        h.controller.toggleManually()
        XCTAssertTrue(h.controller.isRecording)
        XCTAssertEqual(h.captures.first?.startCalls, 1)
        h.controller.toggleManually()
        h.exec.drain()
        XCTAssertTrue(h.controller.canStartManually)
        XCTAssertEqual(h.captures.first?.stopCalls, 1)
        XCTAssertEqual(h.detector.starts, 0)
    }
}
