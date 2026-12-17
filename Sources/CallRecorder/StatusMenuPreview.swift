import AppKit

/// Режим снимков использует тот же сборщик, что и строка меню.
@MainActor
enum StatusMenuSnapshot {
    static func run(arguments: [String]) -> Int32 {
        var state = StatusMenuBuilder.State(updateTitle: "Проверить обновления…")
        var appearance: NSAppearance?
        var snapshot: URL?
        var options = arguments.dropFirst().makeIterator()
        while let option = options.next() {
            switch option {
            case "--state":
                switch options.next() {
                case "idle": state.phase = .idle
                case "recording": state.phase = .recording(app: "Яндекс Телемост", elapsedSeconds: 507)
                case "processing": state.phase = .processing
                case "update": state.updateTitle = "Обновить до 1.6.0…"
                default: return invalidArguments()
                }
            case "--appearance":
                guard let value = options.next(), ["light", "dark"].contains(value) else { return invalidArguments() }
                appearance = NSAppearance(named: value == "dark" ? .darkAqua : .aqua)
            case "--snapshot":
                guard let path = options.next(), !path.isEmpty, !path.hasPrefix("--") else { return invalidArguments() }
                snapshot = URL(fileURLWithPath: path)
            default: return invalidArguments()
            }
        }

        guard let snapshot else { return invalidArguments() }
        return showMenu(appearance: appearance, snapshot: snapshot) {
            StatusMenuBuilder(state: state, target: nil, action: nil).menu
        }
    }

    private static func invalidArguments() -> Int32 {
        let usage = "CallRecorder --menu-preview [--state idle|recording|processing|update] --snapshot <png> [--appearance light|dark]\n"
        FileHandle.standardError.write(Data(usage.utf8))
        return 2
    }

    private static func showMenu(appearance: NSAppearance?, snapshot: URL,
                                 build: () -> NSMenu) -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = appearance
        app.mainMenu = MainMenu.make()
        app.finishLaunching()
        app.activate(ignoringOtherApps: true)
        let delegate = MenuPreviewActions()
        let menu = build()
        menu.appearance = appearance

        // Таймер работает внутри вложенного цикла отслеживания нативного NSMenu.
        var result: Int32 = 1
        if let screen = NSScreen.main {
            let frame = screen.frame
            let rect = NSRect(x: frame.minX, y: frame.maxY - 520, width: frame.width, height: 520)
            let background = MenuSnapshotBackdrop(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            let dark = appearance?.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            background.backgroundColor = NSColor(white: dark ? 0.13 : 0.96, alpha: 1)
            background.hasShadow = false
            background.isOpaque = true
            background.ignoresMouseEvents = true
            background.level = .floating
            background.orderFrontRegardless()
            defer { background.orderOut(nil) }
            delegate.onCapture = {
                result = captureMenu(to: snapshot, backdrop: background)
                menu.cancelTracking()
            }
            let capture = Timer(timeInterval: 0.45, target: delegate, selector: #selector(MenuPreviewActions.capture),
                                userInfo: nil, repeats: false)
            RunLoop.main.add(capture, forMode: .eventTracking)
            menu.popUp(positioning: nil, at: NSPoint(x: frame.midX - 160, y: frame.maxY - 68), in: nil)
            capture.invalidate()
        } else {
            return captureOffscreen(menu, to: snapshot, appearance: appearance)
        }
        return result
    }

    /// В сеансе без экрана нельзя показать NSMenu. Здесь рисуем его текущее содержимое для просмотра.
    private static func captureOffscreen(_ menu: NSMenu, to url: URL, appearance: NSAppearance?) -> Int32 {
        let activeAppearance = appearance ?? NSAppearance(named: .aqua)!
        let dark = activeAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let rows = menu.items.filter { !$0.isHidden }
        let rowHeight: CGFloat = 26
        let padding: CGFloat = 8
        let width: CGFloat = 338
        let margin: CGFloat = 32
        let menuHeight = rows.reduce(2 * padding) { height, item in
            height + (item.view?.frame.height ?? (item.isSeparatorItem ? 9 : rowHeight))
        }
        let size = NSSize(width: width + 2 * margin, height: menuHeight + 2 * margin)
        let image = NSImage(size: size, flipped: false) { bounds in
            activeAppearance.performAsCurrentDrawingAppearance {
                NSColor(white: dark ? 0.13 : 0.96, alpha: 1).setFill()
                bounds.fill()
                let rect = bounds.insetBy(dx: margin, dy: margin)
                let surface = NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowBlurRadius = 16
                shadow.shadowOffset = NSSize(width: 0, height: -5)
                shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.42 : 0.24)
                shadow.set()
                NSColor(white: dark ? 0.19 : 0.99, alpha: 1).setFill()
                surface.fill()
                NSGraphicsContext.restoreGraphicsState()

                func text(_ value: String, x: CGFloat, y: CGFloat, width: CGFloat, font: NSFont, color: NSColor) {
                    let style = NSMutableParagraphStyle()
                    style.lineBreakMode = .byTruncatingTail
                    (value as NSString).draw(in: NSRect(x: x, y: y, width: width, height: font.pointSize + 5),
                                             withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
                }

                var y = rect.maxY - padding
                for item in rows {
                    if let view = item.view as? NSStackView,
                       let labels = view.arrangedSubviews.last as? NSStackView {
                        let subtitle = (labels.arrangedSubviews.last as? NSTextField)?.stringValue ?? ""
                        let height = view.frame.height
                        y -= height
                        let icon = item.title.hasPrefix("Идёт запись") ? item.image
                            : item.image?.withSymbolConfiguration(.init(paletteColors: [.labelColor]))
                        icon?.draw(in: NSRect(x: rect.minX + 27, y: y + (height - 16) / 2, width: 16, height: 16))
                        text(item.title, x: rect.minX + 51, y: y + (subtitle.isEmpty ? 3 : height - 23),
                             width: rect.width - 64, font: .systemFont(ofSize: 15, weight: .semibold), color: .labelColor)
                        if !subtitle.isEmpty {
                            text(subtitle, x: rect.minX + 51, y: y + 2, width: rect.width - 64,
                                 font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
                        }
                    } else if item.isSeparatorItem {
                        y -= 9
                        NSColor.separatorColor.setFill()
                        NSRect(x: rect.minX + 16, y: y + 4, width: rect.width - 32, height: 1).fill()
                    } else {
                        y -= rowHeight
                        let color = item.isEnabled ? NSColor.labelColor : .secondaryLabelColor
                        if let symbol = item.image?.withSymbolConfiguration(.init(paletteColors: [color])) {
                            symbol.draw(in: NSRect(x: rect.minX + 29, y: y + 6, width: 14, height: 14))
                        }
                        if item.state == .on {
                            text("✓", x: rect.minX + 12, y: y + 5, width: 16, font: .menuFont(ofSize: 13), color: color)
                        }
                        text(item.title, x: rect.minX + 51, y: y + 5, width: rect.width - 116,
                             font: .menuFont(ofSize: 13), color: color)
                        if !item.keyEquivalent.isEmpty {
                            let modifiers = item.keyEquivalentModifierMask
                            let glyphs = (modifiers.contains(.control) ? "⌃" : "")
                                + (modifiers.contains(.option) ? "⌥" : "") + (modifiers.contains(.command) ? "⌘" : "")
                            text(glyphs + item.keyEquivalent.uppercased(), x: rect.maxX - 56, y: y + 5, width: 52,
                                 font: .menuFont(ofSize: 12), color: .secondaryLabelColor)
                        }
                    }
                }
            }
            return true
        }
        do {
            guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                  let data = bitmap.representation(using: .png, properties: [:]) else {
                throw SnapshotError.compositeFailed
            }
            try data.write(to: url, options: .atomic)
            FileHandle.standardError.write(Data("Меню отрисовано вне экрана.\n".utf8))
            return 0
        } catch {
            FileHandle.standardError.write(Data("Не удалось сохранить снимок меню: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private enum SnapshotError: LocalizedError {
        case menuNotFound, compositeFailed

        var errorDescription: String? {
            switch self {
            case .menuNotFound: return "Система не показала окно меню."
            case .compositeFailed: return "Система не вернула изображение меню и фона."
            }
        }
    }

    private static func captureMenu(to url: URL, backdrop: NSWindow) -> Int32 {
        do {
            let pid = ProcessInfo.processInfo.processIdentifier
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
            let menu = windows.first { window in
                guard window[kCGWindowOwnerPID as String] as? Int32 == pid,
                      let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                      bounds["Width", default: 0] > 170, bounds["Height", default: 0] > 100 else { return false }
                return window[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.popUpMenuWindow))
            }
            guard let id = menu?[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = menu?[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let width = bounds["Width"], let height = bounds["Height"] else {
                throw SnapshotError.menuNotFound
            }
            let frame = CGRect(x: x, y: y, width: width, height: height)
            let region = frame.insetBy(dx: 52, dy: 52)
            var ids = [UnsafeRawPointer(bitPattern: Int(id)), UnsafeRawPointer(bitPattern: backdrop.windowNumber)]
            guard let windows = CFArrayCreate(kCFAllocatorDefault, &ids, ids.count, nil),
                  let image = CGImage(windowListFromArrayScreenBounds: region, windowArray: windows,
                                      imageOption: [.bestResolution]),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw SnapshotError.compositeFailed
            }
            try png.write(to: url, options: .atomic)
            return 0
        } catch {
            FileHandle.standardError.write(Data("Не удалось сохранить снимок меню: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}

@MainActor
private final class MenuPreviewActions: NSObject {
    var onCapture: (() -> Void)?
    @objc func capture() { onCapture?() }
}

private final class MenuSnapshotBackdrop: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
