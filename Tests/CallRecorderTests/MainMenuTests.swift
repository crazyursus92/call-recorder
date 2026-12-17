import XCTest
import AppKit
@testable import CallRecorder

@MainActor
final class MainMenuTests: XCTestCase {
    private func editItems() throws -> [NSMenuItem] {
        let main = MainMenu.make()
        let edit = try XCTUnwrap(main.items.first { $0.submenu?.title == "Правка" }?.submenu)
        return edit.items
    }

    private func item(_ action: String) throws -> NSMenuItem {
        try XCTUnwrap(editItems().first { $0.action.map(NSStringFromSelector) == action }, "нет пункта \(action)")
    }

    func testEditMenuHasStandardActionsAndShortcuts() throws {
        for (action, key) in [("paste:", "v"), ("copy:", "c"), ("cut:", "x"), ("selectAll:", "a"),
                              ("undo:", "z"), ("redo:", "z")] {
            let i = try item(action)
            XCTAssertEqual(i.keyEquivalent, key, action)
            XCTAssertNil(i.target, "target должен быть nil: действие идёт по responder chain (\(action))")
            XCTAssertTrue(i.keyEquivalentModifierMask.contains(.command), action)
        }
        XCTAssertTrue(try item("redo:").keyEquivalentModifierMask.contains(.shift))
        XCTAssertFalse(try item("undo:").keyEquivalentModifierMask.contains(.shift))
    }
}
