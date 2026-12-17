import Foundation
import XCTest
@testable import CallRecorder

final class ProcessingPreferencesTests: XCTestCase {
    func testAutomaticCutoffIsWrittenOnce() {
        let preferences = DiagnosticPreferences()
        let first = Date(timeIntervalSince1970: 1_798_000_000.25)
        let next = first.addingTimeInterval(60)
        XCTAssertEqual(ProcessingPreferences.automaticStart(in: preferences, now: first), first)
        XCTAssertEqual(preferences.double(forKey: "processingAutoSince"), first.timeIntervalSince1970)
        XCTAssertEqual(ProcessingPreferences.automaticStart(in: preferences, now: next), first)
    }
}
