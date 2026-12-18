import XCTest
import AppKit
@testable import CallRecorder

@MainActor
final class BadgeTests: XCTestCase {

    // MARK: Формат и геометрия

    func testElapsedFormat() {
        XCTAssertEqual(BadgeFormat.elapsed(0), "00:00")
        XCTAssertEqual(BadgeFormat.elapsed(-5), "00:00")
        XCTAssertEqual(BadgeFormat.elapsed(61), "01:01")
        XCTAssertEqual(BadgeFormat.elapsed(3599), "59:59")
        XCTAssertEqual(BadgeFormat.elapsed(3600), "1:00:00")
        XCTAssertEqual(BadgeFormat.elapsed(3725), "1:02:05")
        XCTAssertEqual(BadgeFormat.elapsed(36000 + 59), "10:00:59")
    }

    func testTimerFitsNarrowBadgeOnOneLine() {
        let w = BadgePlacement.size.width - 4
        let short = BadgeTimeView.fittingFontSize("12:34", width: w)
        let long = BadgeTimeView.fittingFontSize("1:02:34", width: w)
        XCTAssertLessThanOrEqual(short, BadgeTimeView.maxFontSize)
        XCTAssertGreaterThanOrEqual(short, 10, "мм:сс читается")
        XCTAssertLessThan(long, short, "с часами — мельче")
        for (s, size) in [("12:34", short), ("1:02:34", long), ("10:00:59", BadgeTimeView.fittingFontSize("10:00:59", width: w))] {
            XCTAssertLessThanOrEqual((s as NSString).size(withAttributes: [.font: BadgeTimeView.font(size)]).width, w, s)
        }
    }

    func testFrameSticksToEdges() {
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let size = BadgePlacement.size, m = BadgePlacement.margin, inset = BadgePlacement.edgeInset
        XCTAssertEqual(size, NSSize(width: 44, height: 156), "узкая вертикальная плашка (с кнопкой экрана)")
        XCTAssertLessThanOrEqual(inset, 2, "прижата к краю")
        let right = BadgePlacement.frame(edge: .right, fraction: 0, visible: visible)
        XCTAssertEqual(right.maxX, visible.maxX - inset)
        XCTAssertEqual(right.maxY, visible.maxY - m)
        let left = BadgePlacement.frame(edge: .left, fraction: 1, visible: visible)
        XCTAssertEqual(left.minX, visible.minX + inset)
        XCTAssertEqual(left.minY, visible.minY + m)
        XCTAssertEqual(left.size, size)
        // Доля вне [0, 1] и NaN не уводят плашку с экрана.
        for f in [-3.0, 7.0, .nan] {
            let r = BadgePlacement.frame(edge: .right, fraction: f, visible: visible)
            XCTAssertTrue(visible.contains(r), "fraction \(f)")
        }
    }

    func testFrameOnSecondScreenWithNegativeOrigin() {
        let visible = NSRect(x: -1920, y: 200, width: 1920, height: 1055)
        let r = BadgePlacement.frame(edge: .right, fraction: BadgePlacement.defaultFraction, visible: visible)
        XCTAssertTrue(visible.contains(r))
        XCTAssertEqual(r.maxX, visible.maxX - BadgePlacement.edgeInset)
    }

    func testDragMovesOnlyAlongEdgeAndSwitchesSide() {
        let visible = NSRect(x: 0, y: 25, width: 1512, height: 920)
        let size = BadgePlacement.size
        // Курсор в правой половине: x прижат к правому краю, y следует за курсором.
        let (e1, f1) = BadgePlacement.dragFrame(mouseX: 1300, proposedMinY: 400, visible: visible)
        XCTAssertEqual(e1, .right)
        XCTAssertEqual(f1.maxX, visible.maxX - BadgePlacement.edgeInset)
        XCTAssertEqual(f1.minY, 400)
        XCTAssertEqual(f1.size, size)
        // Курсор ушёл за середину — плашка перепрыгивает на левый край.
        let (e2, f2) = BadgePlacement.dragFrame(mouseX: 700, proposedMinY: 400, visible: visible)
        XCTAssertEqual(e2, .left)
        XCTAssertEqual(f2.minX, visible.minX + BadgePlacement.edgeInset)
        // Вертикаль ограничена экраном.
        XCTAssertEqual(BadgePlacement.dragFrame(mouseX: 0, proposedMinY: -500, visible: visible).1.minY,
                       visible.minY + BadgePlacement.margin)
        XCTAssertEqual(BadgePlacement.dragFrame(mouseX: 0, proposedMinY: 5000, visible: visible).1.maxY,
                       visible.maxY - BadgePlacement.margin)
        // После отпускания snap возвращает тот же край и высоту.
        let (e3, frac) = BadgePlacement.snap(frame: f2, visible: visible)
        XCTAssertEqual(e3, .left)
        XCTAssertEqual(BadgePlacement.frame(edge: e3, fraction: frac, visible: visible).minY, 400, accuracy: 0.5)
    }

    func testIconOnlyForRealApps() {
        _ = NSApplication.shared
        XCTAssertNil(BadgeIcon.image(bundleID: nil), "ручная запись — без значка")
        XCTAssertNil(BadgeIcon.image(bundleID: "manual"))
        XCTAssertNotNil(BadgeIcon.image(bundleID: "com.apple.finder"))
        XCTAssertNil(BadgeIcon.image(bundleID: "dev.example.nonexistent.\(UUID().uuidString)"))
    }

    func testMaskRoundsInnerSide() {
        let r = BadgeView.mask(edge: .right), l = BadgeView.mask(edge: .left)
        XCTAssertEqual(r.capInsets.left, BadgeView.innerRadius)
        XCTAssertEqual(r.capInsets.right, BadgeView.outerRadius)
        XCTAssertEqual(l.capInsets.left, BadgeView.outerRadius)
        XCTAssertEqual(l.capInsets.right, BadgeView.innerRadius)
    }

    func testSnapRoundTrip() {
        let visible = NSRect(x: 0, y: 25, width: 1512, height: 920)
        // Бросили левее центра, где-то посередине по высоте → левый край, та же высота.
        let dropped = NSRect(x: 300, y: 400, width: 44, height: BadgePlacement.size.height)
        let (edge, f) = BadgePlacement.snap(frame: dropped, visible: visible)
        XCTAssertEqual(edge, .left)
        let placed = BadgePlacement.frame(edge: edge, fraction: f, visible: visible)
        XCTAssertEqual(placed.minY, dropped.minY, accuracy: 0.5)
        // Правее центра и за верхним краем → правый край, самый верх.
        let (e2, f2) = BadgePlacement.snap(frame: NSRect(x: 1468, y: 2000, width: 44, height: BadgePlacement.size.height), visible: visible)
        XCTAssertEqual(e2, .right)
        XCTAssertEqual(f2, 0)
    }

    func testScreenChoice() {
        let main = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let ext = NSRect(x: 1440, y: 0, width: 1920, height: 1080)
        XCTAssertNil(BadgePlacement.screenIndex(panelCenter: nil, mouse: .zero, screens: []))
        // Плашка уже на внешнем экране — остаётся там, где бы ни был курсор.
        XCTAssertEqual(BadgePlacement.screenIndex(panelCenter: NSPoint(x: 2000, y: 500), mouse: NSPoint(x: 10, y: 10),
                                                  screens: [main, ext]), 1)
        // Экран с плашкой отключили → экран с курсором.
        XCTAssertEqual(BadgePlacement.screenIndex(panelCenter: NSPoint(x: 9000, y: 500), mouse: NSPoint(x: 2000, y: 10),
                                                  screens: [main, ext]), 1)
        // Ни плашки, ни курсора на экранах → главный.
        XCTAssertEqual(BadgePlacement.screenIndex(panelCenter: nil, mouse: NSPoint(x: -5000, y: 0), screens: [main, ext]), 0)
    }

    func testShouldShow() {
        XCTAssertFalse(RecordingBadge.shouldShow(active: false, setting: true, override: true))
        XCTAssertTrue(RecordingBadge.shouldShow(active: true, setting: true, override: nil))
        XCTAssertFalse(RecordingBadge.shouldShow(active: true, setting: false, override: nil))
        XCTAssertFalse(RecordingBadge.shouldShow(active: true, setting: true, override: false))
        XCTAssertTrue(RecordingBadge.shouldShow(active: true, setting: false, override: true))
    }

    func testHotKeyForBadge() {
        XCTAssertEqual(HotKeys.keyCode(.toggleBadge), 0x04)   // kVK_ANSI_H
        XCTAssertTrue(HotKeys.help.contains("⌃⌥⌘H"))
    }

    func testDiagnosticLingerAndNoBadgeFlags() throws {
        let o = try FullAppDiagnosticOptions(arguments: ["--diagnose-app", "/tmp/x", "--linger", "30", "--no-badge"])
        XCTAssertEqual(o.linger, 30)
        XCTAssertEqual(o.disabled, [.badge])
        XCTAssertEqual(try FullAppDiagnosticOptions(arguments: ["--diagnose-app", "/tmp/x"]).linger, 0)
        XCTAssertThrowsError(try FullAppDiagnosticOptions(arguments: ["--diagnose-app", "/tmp/x", "--linger", "-1"]))
    }

    // MARK: Жизненный цикл окна

    private final class Box { var state: BadgeState?; var stops = 0 }

    private func makeBadge(setting: Bool = true) -> (RecordingBadge, Box, DiagnosticPreferences) {
        _ = NSApplication.shared
        let box = Box()
        let prefs = DiagnosticPreferences(values: [Keys.showRecordingBadge: setting,
                                                   Keys.badgeEdge: "right", Keys.badgeOffset: 0.33])
        let badge = RecordingBadge(state: { box.state }, prefs: prefs) { box.stops += 1 }
        return (badge, box, prefs)
    }

    func testScreenButtonTogglesSettingDuringRecording() throws {
        _ = NSApplication.shared
        let box = Box()
        var screen = false, toggles: [Bool] = []
        let prefs = DiagnosticPreferences(values: [Keys.showRecordingBadge: true, Keys.badgeEdge: "right", Keys.badgeOffset: 0.33])
        let badge = RecordingBadge(state: { box.state }, prefs: prefs, screenOn: { screen },
                                   onToggleScreen: { toggles.append($0); screen = $0 }) { box.stops += 1 }
        box.state = .recording(startedAt: Date(), source: "zoom.us", bundleID: nil)
        badge.update()
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? BadgePanel }.last)
        let view = panel.badgeView
        XCTAssertEqual(view.screenButton.frame, BadgeView.screenFrame(withIcon: false))
        XCTAssertLessThanOrEqual(view.screenButton.frame.maxY, BadgePlacement.size.height - 8, "кнопка влезает в плашку")
        XCTAssertFalse(view.screenOn)
        XCTAssertEqual(view.screenButton.toolTip, BadgeView.screenOffTip)

        view.screenButton.performClick(nil)
        XCTAssertEqual(toggles, [true])
        XCTAssertTrue(view.screenOn)
        XCTAssertEqual(view.screenButton.toolTip, BadgeView.screenOnTip)
        view.screenButton.performClick(nil)
        XCTAssertEqual(toggles, [true, false])
        XCTAssertFalse(view.screenOn)
        XCTAssertEqual(box.stops, 0, "запись не останавливается")

        box.state = .saving
        badge.update()
        XCTAssertFalse(view.screenButton.isEnabled)
        badge.toggleScreen()
        XCTAssertEqual(toggles, [true, false], "при сохранении не переключается")
        box.state = nil
        badge.update()
    }

    func testPanelExistsOnlyDuringRecordingAndIsInvisibleToCapture() throws {
        let (badge, box, _) = makeBadge()
        badge.update()
        XCTAssertFalse(badge.isVisible, "в простое окна нет")

        box.state = .recording(startedAt: Date().addingTimeInterval(-75), source: "zoom.us", bundleID: nil)
        badge.update()
        XCTAssertTrue(badge.isVisible)
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? BadgePanel }.last)
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertEqual(panel.level, .statusBar)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        for b: NSWindow.CollectionBehavior in [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle] {
            XCTAssertTrue(panel.collectionBehavior.contains(b))
        }
        XCTAssertEqual(panel.frame.size, BadgePlacement.size)
        XCTAssertEqual(panel.badgeView.timeView.string, "01:15")
        XCTAssertEqual(panel.badgeView.iconView.toolTip, "zoom.us", "полное имя источника — в tooltip")
        XCTAssertEqual(panel.badgeView.toolTip, "Идёт запись: zoom.us")
        XCTAssertTrue(panel.badgeView.iconView.isHidden, "bundleID nil — значка нет")
        XCTAssertEqual(panel.badgeView.stopButton.frame, BadgeView.stopFrame(withIcon: false))
        XCTAssertEqual(panel.badgeView.edge, .right)
        XCTAssertTrue(panel.badgeView.dot.pulsing)
        XCTAssertNotNil(panel.badgeView.dot.layer?.animation(forKey: "pulse"))

        // Кнопка ■ останавливает запись.
        panel.badgeView.stopButton.performClick(nil)
        XCTAssertEqual(box.stops, 1)

        // Наведение: вместо точки — «скрыть».
        XCTAssertTrue(panel.badgeView.hideButton.isHidden)
        panel.badgeView.setHovering(true)
        XCTAssertFalse(panel.badgeView.hideButton.isHidden)
        XCTAssertTrue(panel.badgeView.dot.isHidden)
        panel.badgeView.setHovering(false)

        // Сохранение: таймер застыл, кнопка остановки выключена, источник прежний.
        box.state = .saving
        badge.update()
        XCTAssertTrue(badge.isVisible)
        XCTAssertEqual(panel.badgeView.timeView.string, "01:15")
        XCTAssertEqual(panel.badgeView.recLabel.stringValue, "СОХР.")
        XCTAssertEqual(panel.badgeView.toolTip, "Сохранение… (zoom.us)")
        XCTAssertFalse(panel.badgeView.dot.pulsing)
        XCTAssertFalse(panel.badgeView.stopButton.isEnabled)
        XCTAssertEqual(panel.badgeView.iconView.toolTip, "zoom.us")

        box.state = nil
        badge.update()
        XCTAssertFalse(badge.isVisible, "после записи окно уничтожено")
        XCTAssertFalse(panel.isVisible)
    }

    func testHideForSessionDoesNotChangeSettingAndResetsNextRecording() {
        let (badge, box, prefs) = makeBadge()
        box.state = .recording(startedAt: Date(), source: "Вручную", bundleID: nil)
        badge.update()
        XCTAssertTrue(badge.isVisible)

        badge.toggleVisibility()                   // ⌃⌥⌘H
        XCTAssertFalse(badge.isVisible)
        badge.update()                             // любое обновление статуса не возвращает её
        XCTAssertFalse(badge.isVisible)
        XCTAssertTrue(prefs.bool(forKey: Keys.showRecordingBadge), "настройка не меняется")

        badge.toggleVisibility()                   // снова ⌃⌥⌘H — показать
        XCTAssertTrue(badge.isVisible)
        badge.hideForSession()                     // кнопка «скрыть» по наведению
        XCTAssertFalse(badge.isVisible)

        box.state = nil; badge.update()
        XCTAssertNil(badge.sessionOverride)
        box.state = .recording(startedAt: Date(), source: "Telegram", bundleID: "ru.keepcoder.Telegram")
        badge.update()
        XCTAssertTrue(badge.isVisible, "в следующей записи плашка снова видна")
        box.state = nil; badge.update()
    }

    func testSettingOffHidesButHotKeyCanShow() {
        let (badge, box, prefs) = makeBadge(setting: false)
        box.state = .recording(startedAt: Date(), source: "Zoom", bundleID: "us.zoom.xos")
        badge.update()
        XCTAssertFalse(badge.isVisible)
        badge.toggleVisibility()
        XCTAssertTrue(badge.isVisible)
        // Включение настройки во время записи (из окна настроек) — плашка остаётся/появляется.
        prefs.set(true, forKey: Keys.showRecordingBadge)
        badge.update()
        XCTAssertTrue(badge.isVisible)
        box.state = nil; badge.update()
        XCTAssertFalse(badge.isVisible)
        badge.toggleVisibility()                   // в простое ⌃⌥⌘H ничего не делает
        XCTAssertFalse(badge.isVisible)
    }

    func testDragSnapsToEdgeAndRemembersPosition() throws {
        let (badge, box, prefs) = makeBadge()
        box.state = .recording(startedAt: Date(), source: "Zoom", bundleID: "us.zoom.xos")
        badge.update()
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? BadgePanel }.last)
        guard let visible = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: panel.frame.midX, y: panel.frame.midY)) })?.visibleFrame
        else { throw XCTSkip("нет экрана") }
        panel.layoutIfNeeded()   // autolayout не должен ужать окно и сдвинуть его от края
        XCTAssertEqual(panel.frame.size, BadgePlacement.size)
        XCTAssertEqual(panel.frame.maxX, visible.maxX - BadgePlacement.edgeInset, accuracy: 0.5)
        // Тянем курсором в левую половину, ближе к низу: плашка сразу у левого края, x не «плавает».
        badge.dragMoved(mouse: NSPoint(x: visible.minX + 300, y: visible.minY + 120), proposedMinY: visible.minY + 100)
        XCTAssertEqual(panel.frame.minX, visible.minX + BadgePlacement.edgeInset, accuracy: 0.5)
        XCTAssertEqual(panel.frame.minY, visible.minY + 100, accuracy: 0.5)
        XCTAssertEqual(panel.badgeView.edge, .left)
        panel.badgeView.onDragEnded?()
        XCTAssertEqual(prefs.string(forKey: Keys.badgeEdge), "left")
        XCTAssertGreaterThan(prefs.double(forKey: Keys.badgeOffset), 0.5)
        XCTAssertEqual(panel.frame.minY, visible.minY + 100, accuracy: 0.5)
        box.state = nil; badge.update()
    }

    // MARK: Карантин

    private func quarantineDir(_ root: URL, _ id: String, mic: Data?, system: Data?, m4a: Bool = false,
                               markerAge: TimeInterval = 0) throws -> URL {
        let dir = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appendingPathComponent("capture.json"))
        if let mic { try mic.write(to: dir.appendingPathComponent("mic.aac")) }
        if let system { try system.write(to: dir.appendingPathComponent("system.aac")) }
        if m4a { try Data("x".utf8).write(to: dir.appendingPathComponent("mic.m4a")) }
        let marker = dir.appendingPathComponent(RecordingStore.quarantineMarker)
        try Data(#"{"status":"failed"}"#.utf8).write(to: marker)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-markerAge)],
                                              ofItemAtPath: marker.path)
        return dir
    }

    func testQuarantineCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cr-q-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let day: TimeInterval = 86_400
        try quarantineDir(root, "a-empty", mic: Data(), system: Data())                     // 0 байт — удалить
        try quarantineDir(root, "b-missing", mic: nil, system: nil)                         // дорожек нет — удалить
        try quarantineDir(root, "c-half", mic: Data(), system: Data([1, 2, 3]))             // есть данные — оставить
        try quarantineDir(root, "d-m4a", mic: nil, system: nil, m4a: true)                  // есть m4a — оставить
        try quarantineDir(root, "e-old", mic: Data([1]), system: Data([1]), markerAge: 10 * day)  // данные, старше 7 дн.
        // Обычные каталоги без маркера не трогаем, даже пустые.
        let plain = root.appendingPathComponent("f-plain")
        try fm.createDirectory(at: plain, withIntermediateDirectories: true)
        try Data().write(to: plain.appendingPathComponent("mic.aac"))

        // retentionDays = 0: срок не применяется к карантину с данными.
        XCTAssertEqual(RecordingStore.cleanQuarantine(recordings: root, retentionDays: 0), ["a-empty", "b-missing"])
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("e-old").path))
        XCTAssertEqual(RecordingStore.cleanQuarantine(recordings: root, retentionDays: 7), ["e-old"])
        let left = try fm.contentsOfDirectory(atPath: root.path).sorted()
        XCTAssertEqual(left, ["c-half", "d-m4a", "f-plain"])
        XCTAssertEqual(RecordingStore.cleanQuarantine(recordings: root, retentionDays: 7), [])
    }

    func testBootRemovesEmptyQuarantine() throws {
        let h = try Harness()
        try quarantineDir(h.recordings, "20261204-194811-63h8", mic: Data(), system: Data())
        try quarantineDir(h.recordings, "20261205-001503-qhyo", mic: Data([9]), system: Data())
        h.boot()
        let left = try FileManager.default.contentsOfDirectory(atPath: h.recordings.path)
        XCTAssertEqual(left, ["20261205-001503-qhyo"])
        XCTAssertEqual(h.controller.phase, .idle)
    }

    func testBadgeStateFromController() throws {
        let h = try Harness()
        h.boot()
        XCTAssertNil(BadgeState.from(h.controller))
        h.controller.toggleManually()
        guard case .recording(_, let source, let bundle) = BadgeState.from(h.controller) else { return XCTFail() }
        XCTAssertEqual(source, "Вручную")
        XCTAssertNil(bundle)
        h.controller.toggleManually()
        XCTAssertEqual(BadgeState.from(h.controller), .saving)
        h.exec.drain()
        XCTAssertNil(BadgeState.from(h.controller))
    }
}
