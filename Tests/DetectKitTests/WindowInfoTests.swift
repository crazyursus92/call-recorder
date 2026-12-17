import XCTest
@testable import DetectKit

final class WindowInfoTests: XCTestCase {
    func testTrustCheckWithoutPromptDoesNotCrash() {
        // prompt: false не должен показывать системный запрос. Результат зависит от TCC машины.
        _ = WindowInfo.accessibilityTrusted(prompt: false)
    }

    func testTitleForUnknownPIDIsNil() {
        XCTAssertNil(WindowInfo.title(pid: -1))
        XCTAssertNil(WindowInfo.title(pid: 0))
        // У тестового процесса обычно нет окна. Главное — не запросить права и не упасть.
        _ = WindowInfo.title(pid: getpid())
    }
}
