import XCTest
@testable import CallRecorder

final class BundleMoveTests: XCTestCase {
    func testCopiesOnlyMissingValuesOnce() {
        let new = DiagnosticPreferences()
        let old: [String: Any] = ["autoRecord": true, "recordingsFolder": "/old", "s3Bucket": "calls"]
        XCTAssertEqual(BundleMove.copySettings(old: old, current: ["recordingsFolder": "/new"], to: new), 2)
        XCTAssertTrue(new.bool(forKey: "autoRecord"))
        XCTAssertEqual(new.string(forKey: "s3Bucket"), "calls")
        XCTAssertNil(new.string(forKey: "recordingsFolder"))
        XCTAssertTrue(new.bool(forKey: BundleMove.doneKey))
    }

    func testSecondRunDoesNotBringBackOldValues() {
        let new = DiagnosticPreferences()
        XCTAssertEqual(BundleMove.copySettings(old: ["s3Bucket": "calls"], current: [BundleMove.doneKey: true], to: new), 0)
        XCTAssertNil(new.string(forKey: "s3Bucket"))
    }

    func testFreshInstallIsMarked() {
        let new = DiagnosticPreferences()
        XCTAssertEqual(BundleMove.copySettings(old: nil, current: [:], to: new), 0)
        XCTAssertTrue(new.bool(forKey: BundleMove.doneKey))
    }
}
