import XCTest
@testable import AnalysisKit

final class AnalysisServiceTests: XCTestCase {
    func testOnlySubscriptionServices() {
        XCTAssertEqual(AnalysisService.allCases.map(\.rawValue), ["claude-code", "codex-cli"])
    }
}
