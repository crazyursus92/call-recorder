import ApplicationServices
import CoreGraphics
import Foundation

public enum WindowInfo {
    /// Заголовок фокусного или главного окна. Без доверия Accessibility — список окон Core Graphics.
    /// Имя окна без права записи экрана может отсутствовать, тогда nil. Запрос прав отсюда не показывается.
    public static func title(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        if accessibilityTrusted(prompt: false), let title = axTitle(pid: pid) {
            return title
        }
        return cgTitle(pid: pid)
    }

    public static func accessibilityTrusted(prompt: Bool) -> Bool {
        // prompt: false — явно запрещаем системный диалог.
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt as CFBoolean] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Есть ли у процесса обычное окно на экране. Имя окна не нужно, права записи экрана не запрашиваются.
    static func processHasOnScreenWindow(pid: pid_t) -> Bool {
        guard pid > 0, let windows = copyOnScreenWindows() else { return false }
        for window in windows {
            guard ownerPID(window) == pid else { continue }
            let layer = (window[kCGWindowLayer as String] as? Int) ?? (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer == 0 { return true }
        }
        return false
    }

    private static func axTitle(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        // Не даём зависшему процессу держать главный поток дольше четверти секунды.
        AXUIElementSetMessagingTimeout(app, 0.25)
        let attributes = [kAXFocusedWindowAttribute, kAXMainWindowAttribute]
        for attribute in attributes {
            guard let element = copyElement(app, attribute: attribute as CFString) else { continue }
            guard let title = copyString(element, attribute: kAXTitleAttribute as CFString) else { continue }
            if title.contains(where: { !$0.isWhitespace }) { return title }
        }
        return nil
    }

    private static func copyElement(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success, let value else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func copyString(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success, let value else { return nil }
        return value as? String
    }

    private static func cgTitle(pid: pid_t) -> String? {
        guard let windows = copyOnScreenWindows() else { return nil }
        // Список спереди назад: первое обычное окно этого процесса и есть видимое.
        for window in windows {
            guard ownerPID(window) == pid else { continue }
            let layer = (window[kCGWindowLayer as String] as? Int) ?? (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            guard let name = window[kCGWindowName as String] as? String,
                  name.contains(where: { !$0.isWhitespace }) else { continue }
            return name
        }
        return nil
    }

    private static func copyOnScreenWindows() -> [[String: Any]]? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        return CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
    }

    private static func ownerPID(_ window: [String: Any]) -> pid_t? {
        if let pid = window[kCGWindowOwnerPID as String] as? pid_t { return pid }
        if let pid = window[kCGWindowOwnerPID as String] as? Int { return pid_t(pid) }
        if let pid = window[kCGWindowOwnerPID as String] as? NSNumber { return pid.int32Value }
        return nil
    }
}
