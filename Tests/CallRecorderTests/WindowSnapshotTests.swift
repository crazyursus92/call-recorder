import AppKit
import SettingsBridge
import XCTest
@testable import CallRecorder

/// Окна на AppKit (онбординг, управление, плашка записи): ничего не обрезано, всё внутри окна.
/// С переменной `CALLRECORDER_SNAPSHOT_DIR` кладёт туда снимки собственных окон в светлом и тёмном виде.
/// Права и состояния подставные: запросов системе нет.
@MainActor
final class WindowSnapshotTests: XCTestCase {
    private var output: URL? {
        ProcessInfo.processInfo.environment["CALLRECORDER_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0) }
    }
    private let appearances: [(String, NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func snapshot(_ window: NSWindow, _ name: String) async {
        guard let output else { return }
        try? await Task.sleep(nanoseconds: 500_000_000)
        window.displayIfNeeded()
        if let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                               [.boundsIgnoreFraming, .bestResolution]) {
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: output.appendingPathComponent(name + ".png"))
        } else { XCTFail("нет снимка \(name)") }
    }

    /// Видимые виды, выходящие за окно: текст и кнопки должны помещаться целиком.
    private func outside(_ root: NSView) -> [String] {
        root.layoutSubtreeIfNeeded()
        var out: [String] = []
        func walk(_ view: NSView) {
            guard !view.isHidden else { return }
            if view is NSControl {
                let frame = view.convert(view.bounds, to: root)
                if !root.bounds.insetBy(dx: -1, dy: -1).contains(frame) {
                    out.append("\((view as? NSTextField)?.stringValue ?? (view as? NSButton)?.title ?? "\(type(of: view))") \(frame)")
                }
                // Многострочная подпись получила меньше высоты, чем ей нужно.
                if let label = view as? NSTextField, label.maximumNumberOfLines == 0, let cell = label.cell {
                    let need = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: 10_000)).height
                    if need > label.bounds.height + 1 { out.append("обрезана подпись «\(label.stringValue)»") }
                }
                return
            }
            view.subviews.forEach(walk)
        }
        // Снизу у кнопок остаётся поле, они не прижаты к краю окна.
        func buttons(_ view: NSView) -> [NSView] { view is NSButton && !view.isHidden ? [view] : view.subviews.flatMap(buttons) }
        if !(root is NSScrollView), let low = buttons(root).map({ view in
            let frame = view.convert(view.bounds, to: root)
            return root.isFlipped ? root.bounds.maxY - frame.maxY : frame.minY
        }).min(), low < 12 { out.append("кнопка прижата к низу окна: \(low)") }
        walk(root)
        return out
    }

    private func show(_ content: AnyObject, _ view: NSView, title: String, size: NSSize, appearance: NSAppearance.Name) -> (WindowHost, NSWindow) {
        NSApp.appearance = NSAppearance(named: appearance)
        let host = WindowHost()
        host.show(title: title, size: size, content: content, view: view)
        return (host, NSApp.windows.last { $0.title == title }!)
    }

    func testOnboardingFits() async {
        for (suffix, appearance) in appearances {
            for (state, access) in [("", SettingsAccess.notDetermined), ("-denied", .denied)] {
                let content = OnboardingContent(openSettings: {}, done: {}, permissionState: { _ in access })
                let (host, window) = show(content, content.makeView(), title: "Добро пожаловать",
                                          size: NSSize(width: 580, height: 640), appearance: appearance)
                XCTAssertEqual(outside(window.contentView!), [], "онбординг \(suffix)\(state)")
                await snapshot(window, "onboarding\(state)-\(suffix)")
                host.close()
            }
        }
        NSApp.appearance = nil
    }

    func testControlFits() async {
        let recording = ControlStatus(phase: .recording, autoRecord: true, source: "Zoom", startedAt: Date().addingTimeInterval(-754),
                                      upload: "Загрузка: в очереди 2 записи", screenCaptureGranted: true)
        let failed = ControlStatus(phase: .idle, autoRecord: false, error: "Не удалось начать запись: нет доступа к микрофону. Выдайте право в Системных настройках.",
                                   upload: "Загрузка: ошибка, повтор через 5 мин", canRetry: true,
                                   uploaded: ["20261216-100000-clnt", "20261215-120000-revw"], hotkeys: false, screenCaptureGranted: false)
        for (suffix, appearance) in appearances {
            for (name, status, hint) in [("recording", recording, false), ("error", failed, true)] {
                let content = ControlContent(token: "t", showHint: hint)
                let view = content.makeView()
                content.apply(status)
                let (host, window) = show(content, view, title: "Запись звонков",
                                          size: NSSize(width: 360, height: hint ? 345 : 305), appearance: appearance)
                content.apply(status)
                XCTAssertEqual(outside(window.contentView!), [], "управление \(name) \(suffix)")
                await snapshot(window, "control-\(name)-\(suffix)")
                content.disconnect()
                host.close()
            }
        }
        NSApp.appearance = nil
    }

    func testBadgeFits() async {
        for (suffix, appearance) in appearances {
            NSApp.appearance = NSAppearance(named: appearance)
            for (name, state) in [("recording", BadgeState.recording(startedAt: Date().addingTimeInterval(-3754), source: "Zoom", bundleID: "com.apple.finder")),
                                  ("saving", .saving)] {
                let panel = BadgePanel()
                panel.sharingType = .readOnly   // только для снимка: в программе плашка в съёмку экрана не попадает
                panel.badgeView.apply(state, source: "Zoom", bundleID: "com.apple.finder")
                panel.setFrameOrigin(NSPoint(x: 200, y: 200))
                panel.orderFrontRegardless()
                XCTAssertEqual(outside(panel.badgeView), [], "плашка \(name)")
                await snapshot(panel, "badge-\(name)-\(suffix)")
                panel.badgeView.stopTimer()
                panel.close()
            }
        }
        NSApp.appearance = nil
    }
}
