import AppKit

/// Значок в строке меню по иконке приложения «Волна и запись»: четыре полоски и кольцо с точкой.
/// Только AppKit: файл собирается и отдельно, для снимка значков (design/icons/status-preview.sh).
enum StatusIcon {
    static let size = NSSize(width: 22, height: 18)

    /// Ожидание: шаблонный значок, macOS сама красит его под светлую и тёмную строку меню.
    static func idle() -> NSImage {
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.set()
            glyph(dot: 1.9).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Запись звонков"
        return image
    }

    /// Запись: та же волна цветом текста меню и красная точка. Цветной точке нужен не шаблонный значок.
    static func recording() -> NSImage {
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.labelColor.set()
            glyph(dot: nil).fill()
            NSColor.systemRed.set()
            NSBezierPath(ovalIn: centered(radius: 2.6)).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Идёт запись"
        return image
    }

    private static let mid = NSPoint(x: 11, y: 9)

    private static func centered(radius: CGFloat) -> NSRect {
        NSRect(x: mid.x - radius, y: mid.y - radius, width: radius * 2, height: radius * 2)
    }

    /// Полоски, кольцо и (для ожидания) точка одним контуром; кольцо вырезается правилом even-odd.
    private static func glyph(dot: CGFloat?) -> NSBezierPath {
        let path = NSBezierPath()
        path.windingRule = .evenOdd
        for (x, height) in [(1.5, 6.0), (5.0, 12.0), (17.0, 12.0), (20.5, 6.0)] as [(CGFloat, CGFloat)] {
            path.append(NSBezierPath(roundedRect: NSRect(x: x - 1, y: mid.y - height / 2, width: 2, height: height),
                                     xRadius: 1, yRadius: 1))
        }
        path.append(NSBezierPath(ovalIn: centered(radius: 4.1)))
        path.append(NSBezierPath(ovalIn: centered(radius: 2.7)))
        if let dot { path.append(NSBezierPath(ovalIn: centered(radius: dot))) }
        return path
    }
}
