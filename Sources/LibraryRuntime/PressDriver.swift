import AppKit

/// Инструменты проверки нажатий: дерево доступности своего окна и настоящие события через `NSApp.sendEvent`.
/// Разрешение «Универсальный доступ» не нужно: всё происходит внутри своего процесса.
@MainActor
struct PressDriver {
    let window: NSWindow

    /// Элемент дерева доступности (вид AppKit или узел SwiftUI).
    struct Element {
        let object: NSObject

        private func value(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }

        var role: String { (value("accessibilityRole") as? String) ?? "" }
        var label: String {
            for name in ["accessibilityLabel", "accessibilityTitle"] {
                if let s = value(name) as? String, !s.isEmpty { return s }
            }
            return ""
        }
        var help: String { (value("accessibilityHelp") as? String) ?? "" }
        var text: String {
            if !label.isEmpty { return label }
            return (value("accessibilityValue") as? String) ?? ""
        }
        var children: [Any] { (value("accessibilityChildren") as? [Any]) ?? [] }
        var frame: NSRect {
            let selector = NSSelectorFromString("accessibilityFrame")
            guard object.responds(to: selector), let method = object.method(for: selector) else { return .zero }
            typealias Getter = @convention(c) (AnyObject, Selector) -> NSRect
            return unsafeBitCast(method, to: Getter.self)(object, selector)
        }
        var enabled: Bool { flag("isAccessibilityEnabled") ?? true }

        private func flag(_ name: String) -> Bool? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector), let method = object.method(for: selector) else { return nil }
            typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
            return unsafeBitCast(method, to: Getter.self)(object, selector)
        }

        @discardableResult func press() -> Bool { flag("accessibilityPerformPress") ?? false }
        @discardableResult func increment() -> Bool { flag("accessibilityPerformIncrement") ?? false }
        @discardableResult func decrement() -> Bool { flag("accessibilityPerformDecrement") ?? false }
    }

    /// Сначала лист и всплывающие панели (поповер), последним само окно.
    var windows: [NSWindow] {
        var out: [NSWindow] = []
        func add(_ w: NSWindow) {
            if let sheet = w.attachedSheet { add(sheet) }
            for child in w.childWindows ?? [] where child.isVisible { add(child) }
            out.append(w)
        }
        add(window)
        for w in NSApp.windows where w.isVisible && !out.contains(w) && String(describing: Swift.type(of: w)).contains("Popover") {
            out.insert(w, at: 0)
        }
        return out
    }

    /// Без клиента «Универсального доступа» SwiftUI не строит дерево: просим об этом своё же приложение.
    func activateAccessibility() {
        let set = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] {
            NSApp.perform(set, with: NSNumber(value: true), with: name as NSString)
        }
        wake()
    }

    /// Новые окна и виды отдают детей только после первого обращения.
    func wake() {
        let get = NSSelectorFromString("accessibilityAttributeValue:")
        for w in windows { _ = w.contentView?.accessibilityHitTest(NSPoint(x: w.frame.midX, y: w.frame.midY)) }
        for e in elements() where String(describing: Swift.type(of: e.object)).contains("Host") && e.object.responds(to: get) {
            _ = e.object.perform(get, with: "AXChildren" as NSString)
        }
    }

    func elements(in root: NSObject? = nil) -> [Element] {
        var out: [Element] = [], seen = Set<ObjectIdentifier>()
        func walk(_ any: Any, _ depth: Int) {
            guard depth < 60, out.count < 6000, let object = any as? NSObject, seen.insert(ObjectIdentifier(object)).inserted else { return }
            let e = Element(object: object)
            out.append(e)
            e.children.forEach { walk($0, depth + 1) }
            if let view = object as? NSView { view.subviews.forEach { walk($0, depth + 1) } }
        }
        if let root { walk(root, 0) }
        else { for w in windows { walk(w, 0) } }
        return out
    }

    func dump() -> String {
        elements().filter { !$0.label.isEmpty || !$0.role.isEmpty }.map {
            "\($0.role) «\($0.text)» \($0.enabled ? "" : "[выкл] ")\(NSStringFromRect($0.frame)) \(Swift.type(of: $0.object))"
        }.joined(separator: "\n")
    }

    // MARK: События

    private func windowPoint(_ screen: NSPoint, in w: NSWindow) -> NSPoint { w.convertPoint(fromScreen: screen) }

    /// Щелчок мышью в точке экрана: тот же путь, что у настоящего.
    func click(_ screen: NSPoint, in w: NSWindow? = nil) {
        let w = w ?? windows[0]
        let location = windowPoint(screen, in: w)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                 pressure: type == .leftMouseDown ? 1 : 0) else { continue }
            // Отпускание кладём в очередь заранее: кнопки AppKit читают её из своего цикла отслеживания.
            if type == .leftMouseDown, let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 0) {
                NSApp.postEvent(up, atStart: false)
                w.sendEvent(event)
                return
            }
        }
    }

    func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], in w: NSWindow? = nil) {
        let w = w ?? windows[0]
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
                                           characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
        NSApp.sendEvent(event)
    }

    func type(_ text: String) {
        for c in text { key(0, String(c)) }
    }

    /// Колесо мыши. Окно события система из CGEvent не выводит, поэтому проставляем его сами.
    func scroll(at screen: NSPoint, lines: Int32) {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0) else { return }
        // Без окна `locationInWindow` равен экранной точке: кладём туда точку в координатах окна.
        let location = window.convertPoint(fromScreen: screen)
        cg.location = CGPoint(x: location.x, y: (NSScreen.screens.first?.frame.height ?? 0) - location.y)
        guard let event = NSEvent(cgEvent: cg), let field = class_getInstanceVariable(NSEvent.self, "_window") else { return }
        object_setIvar(event, field, window)
        NSApp.sendEvent(event)
    }
}
