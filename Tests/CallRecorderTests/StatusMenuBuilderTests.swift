import AppKit
import XCTest
import ProcessKit
import ProcessingLock
@testable import CallRecorder

final class StatusMenuBuilderTests: XCTestCase {
    @MainActor
    func testIdleMenuHasStartShortcutAndAutoRecordCheckmark() throws {
        let menu = StatusMenuBuilder(state: .init(), target: nil, action: nil).menu
        XCTAssertEqual(menu.items.first?.title, "Ожидание")
        XCTAssertFalse(menu.items.first?.isEnabled ?? true)
        let start = try XCTUnwrap(item(.start, in: menu))
        XCTAssertEqual(start.title, "Начать запись")
        XCTAssertNotNil(start.image)
        XCTAssertEqual(start.keyEquivalent, "r")
        XCTAssertEqual(start.keyEquivalentModifierMask, [.control, .option, .command])
        XCTAssertNil(item(.stop, in: menu))
        XCTAssertEqual(item(.split, in: menu)?.isHidden, true)
        XCTAssertEqual(item(.updates, in: menu)?.isHidden, true)
        XCTAssertEqual(item(.toggleAuto, in: menu)?.state, .on)
        XCTAssertEqual(item(.settings, in: menu)?.keyEquivalent, ",")
    }

    @MainActor
    func testRecordingShowsElapsedTimeAndRecordingCommands() throws {
        let menu = StatusMenuBuilder(state: .init(phase: .recording(app: "Телемост", elapsedSeconds: 127)), target: nil, action: nil).menu
        XCTAssertEqual(menu.items.first?.title, "Идёт запись · 2:07")
        XCTAssertNotNil(menu.items.first?.image)
        let header = try XCTUnwrap(menu.items.first?.view as? NSStackView)
        let labels = try XCTUnwrap(header.arrangedSubviews.last as? NSStackView)
        XCTAssertEqual((labels.arrangedSubviews.last as? NSTextField)?.stringValue, "Телемост")
        XCTAssertEqual(item(.stop, in: menu)?.keyEquivalent, "r")
        XCTAssertEqual(item(.split, in: menu)?.title, "Новая встреча")
        XCTAssertNil(item(.start, in: menu))
    }

    @MainActor
    func testProcessingShowsRetryAndUpdateFromState() {
        let menu = StatusMenuBuilder(state: .init(
            phase: .processing, autoRecord: false, uploadSummary: "Загрузка: ошибка",
            canRetryUpload: true, error: "Нет подключения", updateTitle: "Обновить до 1.6.0…"
        ), target: nil, action: nil).menu
        XCTAssertEqual(menu.items.first?.title, "Обработка записи")
        XCTAssertEqual(item(.toggleAuto, in: menu)?.state, .off)
        XCTAssertNotNil(item(.start, in: menu))
        XCTAssertNotNil(item(.retryUpload, in: menu))
        XCTAssertTrue(menu.items.contains { $0.title == "Загрузка: ошибка" && !$0.isEnabled })
        XCTAssertTrue(menu.items.contains { $0.toolTip == "Нет подключения" && !$0.isEnabled })
        XCTAssertEqual(item(.updates, in: menu)?.title, "Обновить до 1.6.0…")
    }

    @MainActor
    func testOpenMenuKeepsItemIdentityAndEveryCommandDispatches() throws {
        let app = NSApplication.shared
        let receiver = Receiver()
        let menu = StatusMenuBuilder(state: .init(), target: receiver, action: #selector(Receiver.receiveMenuCommand(_:)))
        let items = menu.menu.items
        let header = items.first?.view
        for phase in [StatusMenuBuilder.Phase.recovering, .saving] {
            menu.apply(.init(phase: phase))
            XCTAssertEqual(item(.start, in: menu.menu)?.isEnabled, false)
        }
        menu.apply(.init(autoRecord: false))
        XCTAssertEqual(items.first?.title, "Автозапись выключена")
        let start = try XCTUnwrap(item(.start, in: menu.menu))
        XCTAssertTrue(app.sendAction(try XCTUnwrap(start.action), to: start.target, from: start))
        menu.apply(.init(phase: .recording(app: "Телемост", elapsedSeconds: 9), canRetryUpload: true,
                         modelsTitle: "Модели… (не установлены)", updateTitle: "Проверить обновления…"))
        XCTAssertTrue(item(.stop, in: menu.menu) === start)
        XCTAssertTrue(menu.menu.items.first?.view === header)
        XCTAssertEqual(menu.menu.items, items)
        for index in items.indices where items[index].isEnabled && !items[index].isHidden {
            let item = items[index]
            XCTAssertTrue(app.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        XCTAssertEqual(Set(receiver.commands), Set(StatusMenuBuilder.Command.allCases))
        menu.applyUpdate("Обновить до 1.6.0…")
        XCTAssertEqual(item(.updates, in: menu.menu)?.title, "Обновить до 1.6.0…")
    }

    func testProcessingStatusRequiresAnActiveWorker() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("menu-\(UUID())")
        let recording = folder.appendingPathComponent("20261217-100000-demo")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)
        var state = ProcessingState()
        let first = try XCTUnwrap(ProcessingStage.executable.first)
        state[first].status = .running
        try ProcessingJSON.write(state, to: recording.appendingPathComponent("processing.json"))
        XCTAssertFalse(StatusMenu.processingIsActive(in: [folder]))
        let lock = try RecordingProcessingLock(directory: recording)
        withExtendedLifetime(lock) { XCTAssertTrue(StatusMenu.processingIsActive(in: [folder])) }
    }

    private final class Receiver: NSObject {
        var commands: [StatusMenuBuilder.Command] = []

        @MainActor @objc func receiveMenuCommand(_ sender: NSMenuItem) {
            if let command = StatusMenuBuilder.Command.from(sender) { commands.append(command) }
        }
    }

    @MainActor
    private func item(_ command: StatusMenuBuilder.Command, in menu: NSMenu) -> NSMenuItem? {
        menu.items.first { StatusMenuBuilder.Command.from($0) == command }
    }
}
