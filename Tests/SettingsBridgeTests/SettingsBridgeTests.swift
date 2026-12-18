import Foundation
import SettingsBridge
import XCTest

final class SettingsBridgeTests: XCTestCase {
    func testCommandReplyAndEventRoundTrip() throws {
        var fields = SettingsS3Fields()
        fields.bucket = "test"
        let command = SettingsCommand.saveS3(fields, secret: "typed-secret", test: true)
        let data = try JSONEncoder().encode(command)
        let decoded = try JSONDecoder().decode(SettingsCommand.self, from: data)
        guard case let .saveS3(fields, secret, test) = decoded else { return XCTFail("Unexpected command") }
        XCTAssertEqual(fields.bucket, "test")
        XCTAssertEqual(secret, "typed-secret")
        XCTAssertTrue(test)

        var state = SettingsState()
        state.toggles[.upload] = true
        state.permissions[.microphone] = .granted
        state.hasS3Secret = true
        let reply = try JSONEncoder().encode(SettingsReply(state: state))
        let result = try JSONDecoder().decode(SettingsReply.self, from: reply)
        XCTAssertEqual(result.state.toggles[.upload], true)
        XCTAssertEqual(result.state.permissions[.microphone], .granted)
        XCTAssertTrue(result.state.hasS3Secret)
        XCTAssertFalse(String(decoding: reply, as: UTF8.self).contains("typed-secret"))

        let event = try JSONEncoder().encode(SettingsEvent.state(state))
        guard case .state(let updated) = try JSONDecoder().decode(SettingsEvent.self, from: event) else {
            return XCTFail("Unexpected event")
        }
        XCTAssertTrue(updated.hasS3Secret)
    }
}

final class DockPresenceTests: XCTestCase {
    func testOpenWindowShowsDockIconAndMenuBarDoesNot() {
        XCTAssertEqual(DockPresence.window(automated: false).policy, .regular)
        XCTAssertEqual(DockPresence.menuBarOnly.policy, .accessory)
    }

    func testSnapshotsAndSelfTestsStayOutOfDock() {
        XCTAssertEqual(DockPresence.window(automated: true).policy, .accessory)
    }
}

final class ControlChannelTests: XCTestCase {
    func testAcceptsOnlyItsOwnMainProcess() {
        let ours = ControlChannel.signed(["phase": "idle"], token: "A")
        XCTAssertTrue(ControlChannel.isOurs(ours, token: "A"))
        XCTAssertFalse(ControlChannel.isOurs(ControlChannel.signed(["phase": "idle"], token: "B"), token: "A"))
        XCTAssertFalse(ControlChannel.isOurs(["phase": "idle"], token: "A"), "состояние без токена — от чужой или старой копии")
        XCTAssertFalse(ControlChannel.isOurs(ours, token: ""), "окно без токена не управляет записью")
        XCTAssertFalse(ControlChannel.isOurs(nil, token: "A"))
    }
}
