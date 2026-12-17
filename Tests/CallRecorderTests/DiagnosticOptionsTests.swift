import XCTest
@testable import CallRecorder

final class DiagnosticOptionsTests: XCTestCase {
    func testEveryBisectionCombinationIsIndependent() throws {
        let flags = ["--with-detector", "--with-queue", "--gui", "--start-from-main-after-launch"]
        for mask in 0..<16 {
            var arguments = ["--diagnose", "/tmp/diagnostic-parser-test", "--seconds", "6"]
            arguments += flags.enumerated().compactMap { mask & (1 << $0.offset) != 0 ? $0.element : nil }
            let options = try AppDiagnosticOptions(arguments: arguments)
            XCTAssertEqual(options.capture.seconds, 6)
            XCTAssertEqual(options.capture.directory.path, "/tmp/diagnostic-parser-test")
            XCTAssertEqual(options.withDetector, mask & 1 != 0)
            XCTAssertEqual(options.withQueue, mask & 2 != 0)
            XCTAssertEqual(options.gui, mask & 4 != 0)
            XCTAssertEqual(options.startAfterLaunch, mask & 8 != 0)
        }
    }

    func testBisectionFlagsCanPrecedeDurationAndDefaultsRemainUnchanged() throws {
        let options = try AppDiagnosticOptions(arguments: ["--diagnose", "/tmp/test", "--gui", "--seconds", "1.5", "--with-detector"])
        XCTAssertEqual(options.capture.seconds, 1.5)
        XCTAssertTrue(options.gui)
        XCTAssertTrue(options.withDetector)
        let baseline = try AppDiagnosticOptions(arguments: ["--diagnose", "/tmp/test"])
        XCTAssertEqual(baseline.capture.seconds, 8)
        XCTAssertFalse(baseline.gui || baseline.withDetector || baseline.withQueue || baseline.startAfterLaunch)
    }

    func testInvalidArgumentsFailBeforeAnySubsystemStarts() {
        for tail in [["--gui", "--gui"], ["--seconds"], ["--seconds", "0"], ["--with-keychain"],
                     ["--seconds", "1", "--seconds", "2"], ["--seconds", "--gui", "1"]] {
            XCTAssertThrowsError(try AppDiagnosticOptions(arguments: ["--diagnose", "/tmp/test"] + tail))
        }
    }

    func testDeferredMainStartDoesNotKeepMainQueueOccupiedDuringRecording() throws {
        XCTAssertTrue(Thread.isMainThread)
        try MainActor.assumeIsolated {
            let options = try AppDiagnosticOptions(arguments: ["--diagnose", "/tmp/test", "--start-from-main-after-launch", "--seconds", "0.05"])
            let environment = DiagnosticEnvironment(options: options)
            var starts = 0
            var nextMainBlockRan = false
            // Только Foundation RunLoop с фейковым start: NSApplication, HAL, файлы не используются.
            try environment.run(seconds: 0.05, start: {
                XCTAssertTrue(Thread.isMainThread)
                starts += 1
                DispatchQueue.main.async { nextMainBlockRan = true }
            }, running: { true })
            XCTAssertEqual(starts, 1)
            XCTAssertTrue(nextMainBlockRan, "Нельзя держать цикл записи внутри main.async: следующие main callbacks должны обслуживаться")
        }
    }
}
