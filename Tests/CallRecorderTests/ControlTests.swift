import XCTest
import AppKit
@testable import CallRecorder

@MainActor
final class FakeActions: ControlActions {
    var log: [String] = []
    func toggleRecording() { log.append("toggle") }
    func splitRecording() { log.append("split") }
    func setAutoRecord(_ on: Bool) { log.append("auto:\(on)") }
    func retryUpload() { log.append("retry") }
    func openSettings() { log.append("settings") }
    func openFolder() { log.append("folder") }
    func sendStatus() { log.append("status") }
    func restart() { log.append("restart") }
    func migrateRecordings() { log.append("migrate") }
    func recordingImported(id: String) { log.append("imported:\(id)") }
    func checkForUpdates() { log.append("updateCheck") }
    func installUpdate() { log.append("updateInstall") }
    func sendUpdateStatus() { log.append("updateStatus") }
}

@MainActor
final class ControlTests: XCTestCase {
    // MARK: Видимость иконки

    private let screen = NSRect(x: 0, y: 0, width: 1470, height: 956)

    func testItemOnScreen() {
        XCTAssertTrue(StatusItemVisibility.isOnScreen(itemFrame: NSRect(x: 1200, y: 932, width: 24, height: 24),
                                                      screens: [screen]))
    }

    func testItemHiddenBehindNotchOverflow() {
        // Реальный случай пользователя: System Events даёт x=-4361 при экране 0..1470.
        XCTAssertFalse(StatusItemVisibility.isOnScreen(itemFrame: NSRect(x: -4361, y: 932, width: 24, height: 24),
                                                       screens: [screen]))
    }

    func testItemWithoutWindowOrZeroSize() {
        XCTAssertFalse(StatusItemVisibility.isOnScreen(itemFrame: nil, screens: [screen]))
        XCTAssertFalse(StatusItemVisibility.isOnScreen(itemFrame: NSRect(x: 100, y: 932, width: 0, height: 24),
                                                       screens: [screen]))
        XCTAssertFalse(StatusItemVisibility.isOnScreen(itemFrame: NSRect(x: 100, y: 932, width: 24, height: 24),
                                                       screens: []))
    }

    func testItemOnSecondScreenAndEdges() {
        let left = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        XCTAssertTrue(StatusItemVisibility.isOnScreen(itemFrame: NSRect(x: -300, y: 1056, width: 24, height: 24),
                                                      screens: [screen, left]))
        // Касание края без пересечения — не видна.
        XCTAssertFalse(StatusItemVisibility.isOnScreen(itemFrame: NSRect(x: 1470, y: 932, width: 24, height: 24),
                                                       screens: [screen]))
    }

    // MARK: Команды

    func testPhaseChangeIsSentImmediately() {
        XCTAssertTrue(ControlStatus.sendsImmediately(sent: nil, now: .idle))
        XCTAssertTrue(ControlStatus.sendsImmediately(sent: .idle, now: .recording))
        XCTAssertTrue(ControlStatus.sendsImmediately(sent: .recording, now: .saving))
        XCTAssertFalse(ControlStatus.sendsImmediately(sent: .recording, now: .recording))
    }

    func testParseRequiresMatchingToken() {
        let info = ControlMessage(command: .toggleRecording).userInfo(token: "abc")
        XCTAssertEqual(ControlMessage.parse(info, expectedToken: "abc"), ControlMessage(command: .toggleRecording))
        XCTAssertNil(ControlMessage.parse(info, expectedToken: "other"))
        XCTAssertNil(ControlMessage.parse(info, expectedToken: ""))
        XCTAssertNil(ControlMessage.parse(["cmd": "toggleRecording"], expectedToken: "abc"))
        XCTAssertNil(ControlMessage.parse(["cmd": "rm -rf", "token": "abc"], expectedToken: "abc"))
        XCTAssertNil(ControlMessage.parse(nil, expectedToken: "abc"))
    }

    func testSetAutoRecordNeedsValue() {
        XCTAssertNil(ControlMessage.parse(["cmd": "setAutoRecord", "token": "t"], expectedToken: "t"))
        let on = ControlMessage(command: .setAutoRecord, value: true).userInfo(token: "t")
        XCTAssertEqual(ControlMessage.parse(on, expectedToken: "t")?.value, true)
    }

    func testImportedRecordingNeedsPlainId() {
        for id in [nil, "", "../20261205-101010-abcd", "20261205-101010-abcd/.."] {
            let info = ControlMessage(command: .recordingImported, id: id).userInfo(token: "t")
            XCTAssertNil(ControlMessage.parse(info, expectedToken: "t"), id ?? "nil")
        }
    }

    func testRouterDispatchesEveryCommandAndRepliesWithStatus() {
        let expected: [ControlCommand: [String]] = [
            .toggleRecording: ["toggle", "status"],
            .splitRecording: ["split", "status"],
            .setAutoRecord: ["auto:false", "status"],
            .retryUpload: ["retry", "status"],
            .openSettings: ["settings", "status"],
            .openFolder: ["folder", "status"],
            .requestStatus: ["status"],
            .restart: ["restart", "status"],
            .migrateRecordings: ["migrate", "status"],
            .recordingImported: ["imported:20261205-101010-abcd", "status"],
            .checkForUpdates: ["updateCheck", "status"],
            .installUpdate: ["updateInstall", "status"],
            .requestUpdateStatus: ["updateStatus", "status"],
        ]
        XCTAssertEqual(Set(expected.keys), Set(ControlCommand.allCases))
        for (cmd, log) in expected {
            let a = FakeActions()
            let info = ControlMessage(command: cmd, value: cmd == .setAutoRecord ? false : nil,
                                      id: cmd == .recordingImported ? "20261205-101010-abcd" : nil).userInfo(token: "t")
            ControlRouter.route(try! XCTUnwrap(ControlMessage.parse(info, expectedToken: "t")), to: a)
            XCTAssertEqual(a.log, log, cmd.rawValue)
        }
    }

    // MARK: Статус

    func testStatusRoundTripThroughPlist() throws {
        let s = ControlStatus(phase: .recording, autoRecord: true, source: "Zoom",
                              startedAt: Date(timeIntervalSince1970: 1_800_000_000), error: "сбой",
                              upload: "Загрузка: в очереди 2, ошибка: 403", canRetry: true,
                              uploaded: ["20261205-101010-abcd"], hotkeys: false)
        // Distributed notifications принимают только plist-типы.
        XCTAssertTrue(PropertyListSerialization.propertyList(s.dictionary(), isValidFor: .binary))
        XCTAssertEqual(ControlStatus(dictionary: s.dictionary()), s)
        XCTAssertNil(ControlStatus(dictionary: ["phase": "bogus"]))
    }

    func testStatusText() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(ControlStatus(phase: .recording, autoRecord: false, source: "Telegram", startedAt: t0)
            .statusText(now: t0.addingTimeInterval(125)), "Запись: Telegram, 2:05")
        XCTAssertEqual(ControlStatus(phase: .idle, autoRecord: true).statusText(), "Ожидание звонка")
        XCTAssertEqual(ControlStatus(phase: .idle, autoRecord: false).statusText(), "Ожидание (автозапись выключена)")
        XCTAssertEqual(ControlStatus(phase: .saving, autoRecord: true).statusText(), "Сохранение записи…")
        XCTAssertFalse(ControlStatus(phase: .saving, autoRecord: true).canToggle)
        XCTAssertFalse(ControlStatus(phase: .recovering, autoRecord: true).canToggle)
    }

    func testStatusFromControllerFollowsRecording() throws {
        let h = try Harness()
        h.boot()
        var s = ControlStatus.make(from: h.controller, autoRecord: false, hotkeys: true)
        XCTAssertEqual(s.phase, .idle)
        h.controller.toggleManually()
        s = ControlStatus.make(from: h.controller, autoRecord: false, hotkeys: true)
        XCTAssertEqual(s.phase, .recording)
        XCTAssertEqual(s.source, "вручную")
        XCTAssertNotNil(s.startedAt)
        h.controller.toggleManually()
        XCTAssertEqual(ControlStatus.make(from: h.controller, autoRecord: false, hotkeys: true).phase, .saving)
        h.exec.drain()
        XCTAssertEqual(ControlStatus.make(from: h.controller, autoRecord: false, hotkeys: true).phase, .idle)
    }

    // MARK: Сочетания и окно

    func testHotKeyBindings() {
        XCTAssertEqual(HotKeys.keyCode(.toggleRecording), 0x0F)   // kVK_ANSI_R
        XCTAssertEqual(HotKeys.keyCode(.showControl), 0x2E)       // kVK_ANSI_M
        XCTAssertEqual(HotKeys.modifiers, 0x0100 | 0x0800 | 0x1000) // cmdKey | optionKey | controlKey
        XCTAssertTrue(HotKeys.help.contains("⌃⌥⌘R") && HotKeys.help.contains("⌃⌥⌘M"))
    }

    func testHotKeysRegisterAndUnregister() throws {
        let keys = HotKeys()
        // Если сочетание уже занято (например, запущен сам CallRecorder), регистрация честно вернёт false.
        guard keys.register() else { keys.unregister(); throw XCTSkip("сочетание занято другим процессом") }
        XCTAssertEqual(keys.registered, Set(HotKeys.Action.allCases))
        keys.unregister()
        XCTAssertTrue(keys.registered.isEmpty)
    }

    func testLaunchSlots() {
        XCTAssertEqual(WindowLauncher.slot(for: WindowProcess.libraryArg), "library")
        XCTAssertEqual(WindowLauncher.slot(for: WindowProcess.settingsArg), "window")
        XCTAssertEqual(WindowLauncher.slot(for: WindowProcess.onboardingArg), "window")
    }

    func testStatusCarriesHiddenMenuIcon() {
        var s = ControlStatus(phase: .idle, autoRecord: true)
        XCTAssertEqual(ControlStatus(dictionary: s.dictionary())?.menuIconHidden, false)
        s.menuIconHidden = true
        XCTAssertEqual(ControlStatus(dictionary: s.dictionary()), s)
        XCTAssertTrue(HotKeys.help.contains("⌃⌥⌘M — библиотека"))
    }
}
