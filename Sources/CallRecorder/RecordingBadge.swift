import AppKit
import QuartzCore

// Плашка записи: узкая вертикальная «таблетка» у бокового края экрана, пока идёт запись или «Сохранение…».
// Создаётся при старте записи и уничтожается после окончания; в простое ни окна, ни таймеров.

/// Что показывает плашка. nil — записи нет, плашки нет.
enum BadgeState: Equatable {
    /// bundleID — приложение-источник (иконка); nil — ручная запись.
    case recording(startedAt: Date, source: String, bundleID: String?)
    case saving

    @MainActor
    static func from(_ c: RecorderController) -> BadgeState? {
        switch c.phase {
        case .recording:
            return c.session.map { .recording(startedAt: $0.startedAt, source: $0.appName, bundleID: $0.appBundleID) }
        case .saving: return .saving
        case .idle, .recovering: return nil
        }
    }
}

enum BadgeFormat {
    /// mm:ss, после часа — h:mm:ss.
    static func elapsed(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

enum BadgeEdge: String { case left, right }

/// Геометрия плашки: край экрана + доля высоты от верха (переживает смену разрешения/экрана).
enum BadgePlacement {
    static let size = NSSize(width: 44, height: 156)
    /// Отступ сверху/снизу visibleFrame.
    static let margin: CGFloat = 8
    /// Отступ от бокового края: прижата вплотную.
    static let edgeInset: CGFloat = 0
    static let defaultFraction = 0.33

    static func frame(size: NSSize = size, edge: BadgeEdge, fraction: Double, visible: NSRect) -> NSRect {
        let f = fraction.isFinite ? min(max(fraction, 0), 1) : defaultFraction
        let x = edge == .right ? visible.maxX - size.width - edgeInset : visible.minX + edgeInset
        let travel = max(0, visible.height - size.height - 2 * margin)
        let y = visible.maxY - margin - size.height - travel * CGFloat(f)
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    /// После перетаскивания: ближайший край и доля по вертикали.
    static func snap(frame: NSRect, visible: NSRect) -> (BadgeEdge, Double) {
        let edge: BadgeEdge = frame.midX < visible.midX ? .left : .right
        let travel = max(0, visible.height - frame.height - 2 * margin)
        let fromTop = visible.maxY - margin - frame.maxY
        let fraction = travel > 0 ? Double(min(max(fromTop / travel, 0), 1)) : 0
        return (edge, fraction)
    }

    /// Во время перетаскивания плашка не отрывается от края: по вертикали идёт за курсором (в пределах экрана),
    /// край — тот, к половине которого ближе курсор.
    static func dragFrame(size: NSSize = size, mouseX: CGFloat, proposedMinY: CGFloat, visible: NSRect) -> (BadgeEdge, NSRect) {
        let edge: BadgeEdge = mouseX < visible.midX ? .left : .right
        let lo = visible.minY + margin, hi = max(lo, visible.maxY - margin - size.height)
        let y = min(max(proposedMinY, lo), hi)
        let x = edge == .right ? visible.maxX - size.width - edgeInset : visible.minX + edgeInset
        return (edge, NSRect(origin: NSPoint(x: x, y: y), size: size))
    }

    /// Экран: где плашка уже стоит → где курсор → первый (главный, со строкой меню). nil — экранов нет.
    static func screenIndex(panelCenter: NSPoint?, mouse: NSPoint, screens: [NSRect]) -> Int? {
        guard !screens.isEmpty else { return nil }
        if let c = panelCenter, let i = screens.firstIndex(where: { $0.contains(c) }) { return i }
        if let i = screens.firstIndex(where: { NSMouseInRect(mouse, $0, false) }) { return i }
        return 0
    }
}

/// Решает, когда плашка существует. Окно и секундный таймер живут только пока плашка видна.
@MainActor
final class RecordingBadge {
    private let state: () -> BadgeState?
    private let prefs: AppPreferences
    private let onStop: () -> Void
    /// Включена ли запись экрана (переключатель на плашке) и что делать при нажатии.
    private let screenOn: () -> Bool
    private let onToggleScreen: (Bool) -> Void
    /// Явное решение пользователя в текущей записи (⌃⌥⌘H, «скрыть»); сбрасывается, когда запись закончилась.
    private(set) var sessionOverride: Bool?
    private var panel: BadgePanel?
    private var lastSource = ""
    private var lastBundleID: String?
    private var observers: [NSObjectProtocol] = []

    /// Диагностика: куда встала плашка.
    var trace: ((String) -> Void)?

    var isVisible: Bool { panel != nil }
    var panelFrame: NSRect? { panel?.frame }
    var panelWindowNumber: Int? { panel?.windowNumber }

    init(state: @escaping () -> BadgeState?, prefs: AppPreferences,
         screenOn: @escaping () -> Bool = { false }, onToggleScreen: @escaping (Bool) -> Void = { _ in },
         onStop: @escaping () -> Void) {
        self.state = state
        self.prefs = prefs
        self.screenOn = screenOn
        self.onToggleScreen = onToggleScreen
        self.onStop = onStop
    }

    /// Подписки без таймеров: изменение состояния записи и смена экранов.
    func observe() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .recordingStateChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        })
        observers.append(nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                        queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        })
    }

    static func shouldShow(active: Bool, setting: Bool, override: Bool?) -> Bool {
        active && (override ?? setting)
    }

    func update() {
        guard let st = state() else {
            sessionOverride = nil      // следующая запись снова по настройке
            destroy()
            return
        }
        if case .recording(_, let source, let bundle) = st { lastSource = source; lastBundleID = bundle }
        guard Self.shouldShow(active: true, setting: prefs.bool(forKey: Keys.showRecordingBadge),
                              override: sessionOverride) else { destroy(); return }
        if panel == nil { create() }
        panel?.badgeView.apply(st, source: lastSource, bundleID: lastBundleID)
        panel?.badgeView.setScreen(on: screenOn())
    }

    /// Кнопка экрана на плашке.
    func toggleScreen() {
        guard case .recording = state() else { return }
        onToggleScreen(!screenOn())
        update()
    }

    /// ⌃⌥⌘H: скрыть/показать в текущей записи, настройку не меняет.
    func toggleVisibility() {
        guard state() != nil else { return }
        sessionOverride = !isVisible
        update()
    }

    func hideForSession() {
        sessionOverride = false
        update()
    }

    // MARK: Окно

    private func create() {
        let p = BadgePanel()
        p.badgeView.onStop = { [weak self] in self?.onStop() }
        p.badgeView.onHide = { [weak self] in self?.hideForSession() }
        p.badgeView.onToggleScreen = { [weak self] in self?.toggleScreen() }
        p.badgeView.onDragMoved = { [weak self] mouse, y in self?.dragMoved(mouse: mouse, proposedMinY: y) }
        p.badgeView.onDragEnded = { [weak self] in self?.dragEnded() }
        panel = p
        reposition()
        p.orderFrontRegardless()
        trace?("badge shown: frame=\(p.frame), sharingType=\(p.sharingType.rawValue), level=\(p.level.rawValue)")
    }

    private func destroy() {
        guard let p = panel else { return }
        panel = nil
        p.badgeView.stopTimer()
        p.orderOut(nil)
        p.close()
    }

    private var edge: BadgeEdge { BadgeEdge(rawValue: prefs.string(forKey: Keys.badgeEdge) ?? "") ?? .right }
    private var fraction: Double { prefs.double(forKey: Keys.badgeOffset) }

    private func visibleFrame(panelCenter: NSPoint?) -> NSRect? {
        let screens = NSScreen.screens
        guard let i = BadgePlacement.screenIndex(panelCenter: panelCenter, mouse: NSEvent.mouseLocation,
                                                  screens: screens.map(\.frame)) else { return nil }
        return screens[i].visibleFrame
    }

    /// Встать к сохранённому краю. Экран тот же, если он ещё есть, иначе — с курсором/главный.
    func reposition() {
        guard let p = panel else { return }
        let center = p.isVisible ? NSPoint(x: p.frame.midX, y: p.frame.midY) : nil
        guard let visible = visibleFrame(panelCenter: center) else { return }
        let target = BadgePlacement.frame(edge: edge, fraction: fraction, visible: visible)
        p.badgeView.edge = edge
        p.setFrame(target, display: true)
        trace?("badge reposition: target=\(target), frame=\(p.frame), visible=\(visible), screens=\(NSScreen.screens.map(\.frame))")
    }

    /// Перетаскивание: вдоль края по вертикали, перенос на другой край — когда курсор ушёл за середину экрана.
    func dragMoved(mouse: NSPoint, proposedMinY: CGFloat) {
        guard let p = panel else { return }
        let screens = NSScreen.screens
        guard let i = BadgePlacement.screenIndex(panelCenter: nil, mouse: mouse, screens: screens.map(\.frame)) else { return }
        let (e, f) = BadgePlacement.dragFrame(mouseX: mouse.x, proposedMinY: proposedMinY, visible: screens[i].visibleFrame)
        p.badgeView.edge = e
        p.setFrame(f, display: true)
    }

    private func dragEnded() {
        guard let p = panel else { return }
        guard let visible = visibleFrame(panelCenter: NSPoint(x: p.frame.midX, y: p.frame.midY)) else { return }
        let (e, f) = BadgePlacement.snap(frame: p.frame, visible: visible)
        prefs.set(e.rawValue, forKey: Keys.badgeEdge)
        prefs.set(f, forKey: Keys.badgeOffset)
        p.badgeView.edge = e
        p.setFrame(BadgePlacement.frame(edge: e, fraction: f, visible: visible), display: true)
    }
}

/// Неактивирующая панель: не крадёт фокус, на всех Spaces, поверх полноэкранных окон, не видна в демонстрации.
final class BadgePanel: NSPanel {
    let badgeView = BadgeView(frame: NSRect(origin: .zero, size: BadgePlacement.size))

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: BadgePlacement.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none                 // не попадает в скриншоты/демонстрацию (где система это соблюдает)
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        title = "CallRecorder REC"
        contentView = badgeView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Кнопка, которая срабатывает с первого клика в неактивном окне.
final class BadgeButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Пульсирующая красная точка: анимация Core Animation (рендер-сервер), без таймеров в процессе.
final class BadgeDot: NSView {
    var color: NSColor = .systemRed { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override func updateLayer() {
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = bounds.width / 2
    }

    var pulsing = false {
        didSet {
            guard pulsing != oldValue else { return }
            if pulsing {
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = 1.0; a.toValue = 0.25
                a.duration = 0.9; a.autoreverses = true; a.repeatCount = .infinity
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer?.add(a, forKey: "pulse")
            } else {
                layer?.removeAnimation(forKey: "pulse")
            }
        }
    }
}

/// Таймер одной строкой на CATextLayer мелким моноширинным шрифтом: смена текста раз в секунду не трогает
/// autolayout и AppKit-контролы (NSTextField стоил ~0,2 % CPU, слой — около нуля).
final class BadgeTimeView: NSView {
    static let height: CGFloat = 14
    static let maxFontSize: CGFloat = 11
    private let text = CATextLayer()
    private(set) var string = ""
    private(set) var fontSize = maxFontSize

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        text.alignmentMode = .center
        text.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "foregroundColor": NSNull(),
                        "font": NSNull(), "fontSize": NSNull()]
        layer?.addSublayer(text)
        applyFont(Self.maxFontSize)
        color = .white
    }
    required init?(coder: NSCoder) { fatalError() }

    static func font(_ size: CGFloat) -> NSFont { .monospacedSystemFont(ofSize: size, weight: .semibold) }

    /// Самый крупный кегль ≤ maxFontSize, при котором строка влезает в ширину (`12:34` — 11 pt, `1:02:34` — мельче).
    static func fittingFontSize(_ s: String, width: CGFloat) -> CGFloat {
        var size = maxFontSize
        while size > 7, (s as NSString).size(withAttributes: [.font: font(size)]).width > width { size -= 0.5 }
        return size
    }

    private func applyFont(_ size: CGFloat) {
        fontSize = size
        text.font = Self.font(size)
        text.fontSize = size
    }

    var color: NSColor = .white {
        didSet {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            text.foregroundColor = color.cgColor
            CATransaction.commit()
        }
    }

    func setText(_ s: String) {
        guard s != string else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        // Кегль пересчитывается только при смене длины строки (мм:сс → ч:мм:сс), не каждую секунду.
        if s.count != string.count { applyFont(Self.fittingFontSize(s, width: bounds.width - 4)) }
        text.string = s
        CATransaction.commit()
        string = s
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let h = ceil(fontSize * 1.3)
        text.frame = NSRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        text.contentsScale = window?.backingScaleFactor ?? 2
    }
}

/// Иконка источника — только для настоящего приложения (NSRunningApplication / Finder).
/// Ручная запись и приложение без иконки — nil, значка нет.
enum BadgeIcon {
    static func image(bundleID: String?) -> NSImage? {
        guard let bundleID, !bundleID.isEmpty, bundleID != "manual" else { return nil }
        if let icon = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.icon { return icon }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return nil
    }
}

/// Содержимое плашки сверху вниз: ● · REC · 12:34 · иконка приложения-источника (если есть) · ■ · экран вкл/выкл. По наведению вместо точки — «скрыть».
/// Перетаскивается за фон вдоль края.
final class BadgeView: NSVisualEffectView {
    var onStop: (() -> Void)?
    var onHide: (() -> Void)?
    var onToggleScreen: (() -> Void)?
    var onDragMoved: ((_ mouse: NSPoint, _ proposedMinY: CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?

    let dot = BadgeDot(frame: NSRect(x: 18, y: 12, width: 8, height: 8))
    let recLabel = NSTextField(labelWithString: "REC")
    let timeView = BadgeTimeView(frame: NSRect(x: 0, y: 42, width: 44, height: BadgeTimeView.height))
    let iconView = NSImageView(frame: NSRect(x: 13, y: 66, width: 18, height: 18))
    let stopButton = BadgeButton(frame: stopFrame(withIcon: true))
    let hideButton = BadgeButton(frame: NSRect(x: 12, y: 6, width: 20, height: 20))
    let screenButton = BadgeButton(frame: screenFrame(withIcon: true))
    private(set) var screenOn = false
    private(set) var hovering = false
    private var iconKey: String?
    private var timer: Timer?
    private var startedAt: Date?
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?
    private var dragged = false

    /// К какому краю прижата: со стороны края углы почти прямые, с внутренней — скруглённые.
    var edge: BadgeEdge = .right {
        didSet { if edge != oldValue { maskImage = Self.mask(edge: edge) } }
    }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        maskImage = Self.mask(edge: edge)
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// ■ под иконкой; без иконки — по центру освободившегося места.
    static func stopFrame(withIcon: Bool) -> NSRect {
        NSRect(x: 10, y: withIcon ? 94 : 77, width: 24, height: 24)
    }

    /// Переключатель записи экрана — под ■.
    static func screenFrame(withIcon: Bool) -> NSRect {
        stopFrame(withIcon: withIcon).offsetBy(dx: 0, dy: 26)
    }

    static let screenOnTip = "Экран записывается. Нажмите, чтобы выключить"
    static let screenOffTip = "Экран не записывается. Нажмите, чтобы включить"

    static let innerRadius: CGFloat = 14
    static let outerRadius: CGFloat = 4

    /// Контур плашки: внутренняя сторона скруглена innerRadius, сторона у края экрана — outerRadius.
    static func outline(in rect: NSRect, edge: BadgeEdge) -> NSBezierPath {
        let (rl, rr) = edge == .right ? (innerRadius, outerRadius) : (outerRadius, innerRadius)
        let p = NSBezierPath()
        p.move(to: NSPoint(x: rect.minX + rl, y: rect.minY))
        p.line(to: NSPoint(x: rect.maxX - rr, y: rect.minY))
        p.appendArc(withCenter: NSPoint(x: rect.maxX - rr, y: rect.minY + rr), radius: rr, startAngle: 270, endAngle: 360)
        p.line(to: NSPoint(x: rect.maxX, y: rect.maxY - rr))
        p.appendArc(withCenter: NSPoint(x: rect.maxX - rr, y: rect.maxY - rr), radius: rr, startAngle: 0, endAngle: 90)
        p.line(to: NSPoint(x: rect.minX + rl, y: rect.maxY))
        p.appendArc(withCenter: NSPoint(x: rect.minX + rl, y: rect.maxY - rl), radius: rl, startAngle: 90, endAngle: 180)
        p.line(to: NSPoint(x: rect.minX, y: rect.minY + rl))
        p.appendArc(withCenter: NSPoint(x: rect.minX + rl, y: rect.minY + rl), radius: rl, startAngle: 180, endAngle: 270)
        p.close()
        return p
    }

    /// Растягиваемая маска по контуру `outline`.
    static func mask(edge: BadgeEdge) -> NSImage {
        let (rl, rr) = edge == .right ? (innerRadius, outerRadius) : (outerRadius, innerRadius)
        let v = innerRadius
        let img = NSImage(size: NSSize(width: rl + rr + 1, height: v * 2 + 1), flipped: false) { rect in
            NSColor.black.setFill()
            outline(in: rect, edge: edge).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: v, left: rl, bottom: v, right: rr)
        img.resizingMode = .stretch
        return img
    }

    private func build() {
        recLabel.font = .systemFont(ofSize: 9, weight: .heavy)
        recLabel.textColor = .systemRed
        recLabel.alignment = .center
        recLabel.frame = NSRect(x: 0, y: 25, width: 44, height: 13)
        iconView.imageScaling = .scaleProportionallyUpOrDown

        configure(stopButton, symbol: "stop.fill", size: 13, tip: "Остановить запись", action: #selector(stopTapped))
        configure(hideButton, symbol: "eye.slash", size: 11, tip: "Скрыть плашку до конца записи (⌃⌥⌘H)",
                  action: #selector(hideTapped))
        hideButton.isHidden = true
        configure(screenButton, symbol: "display", size: 13, tip: Self.screenOffTip, action: #selector(screenTapped))
        setScreen(on: false)
        // Фиксированные кадры без autolayout: окно не ужимается и секундный тик не запускает разметку.
        for v in [dot, recLabel, timeView, iconView, stopButton, screenButton, hideButton] as [NSView] { addSubview(v) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    private func configure(_ b: NSButton, symbol: String, size: CGFloat, tip: String, action: Selector) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(cfg)
        b.imagePosition = .imageOnly
        b.isBordered = false
        b.contentTintColor = .labelColor
        b.toolTip = tip
        b.target = self
        b.action = action
    }

    // MARK: Состояние

    func apply(_ st: BadgeState, source: String, bundleID: String?) {
        let key = "\(bundleID ?? "manual")|\(source)"
        if key != iconKey {
            iconKey = key
            let img = BadgeIcon.image(bundleID: bundleID)
            iconView.image = img
            iconView.isHidden = img == nil
            stopButton.frame = Self.stopFrame(withIcon: img != nil)
            screenButton.frame = Self.screenFrame(withIcon: img != nil)
        }
        switch st {
        case .recording(let started, _, _):
            toolTip = "Идёт запись: \(source)"
            startedAt = started
            dot.color = .systemRed
            dot.pulsing = true
            recLabel.stringValue = "REC"
            recLabel.textColor = .systemRed
            timeView.color = .white
            stopButton.isEnabled = true
            screenButton.isEnabled = true
            tick()
            startTimer()
        case .saving:
            toolTip = "Сохранение… (\(source))"
            stopTimer()
            startedAt = nil
            dot.pulsing = false
            dot.color = .systemGray
            recLabel.stringValue = "СОХР."
            recLabel.textColor = .secondaryLabelColor
            // Итоговая длительность застывает серой; если плашку показали уже при сохранении — прочерки.
            if timeView.string.isEmpty { timeView.setText("--:--") }
            timeView.color = .secondaryLabelColor
            stopButton.isEnabled = false
            screenButton.isEnabled = false
        }
        iconView.toolTip = source
    }

    /// 1 Гц только пока плашка существует и идёт запись.
    private func startTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stopTimer() { timer?.invalidate(); timer = nil }

    private func tick() {
        guard let startedAt else { return }
        timeView.setText(BadgeFormat.elapsed(Int(Date().timeIntervalSince(startedAt))))
    }

    @objc private func stopTapped() { onStop?() }
    @objc private func hideTapped() { onHide?() }
    @objc private func screenTapped() { onToggleScreen?() }

    /// Включено — белый значок экрана, выключено — тусклый.
    func setScreen(on: Bool) {
        screenOn = on
        screenButton.contentTintColor = on ? .white : .tertiaryLabelColor
        screenButton.toolTip = on ? Self.screenOnTip : Self.screenOffTip
        screenButton.setAccessibilityLabel(on ? "Запись экрана включена" : "Запись экрана выключена")
    }

    // MARK: Наведение и перетаскивание

    func setHovering(_ h: Bool) {
        hovering = h
        hideButton.isHidden = !h
        dot.isHidden = h
    }

    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Клики по меткам и фону — перетаскивание; кнопки работают сами.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let hit, hit is NSButton { return hit }
        return hit == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        guard let w = window else { return }
        dragStart = (NSEvent.mouseLocation, w.frame.origin)
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let s = dragStart else { return }
        let m = NSEvent.mouseLocation
        onDragMoved?(m, s.origin.y + m.y - s.mouse.y)
        dragged = true
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
        if dragged { dragged = false; onDragEnded?() }
    }
}
