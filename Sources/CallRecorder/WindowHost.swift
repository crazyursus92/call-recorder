import AppKit

/// Одно окно на AppKit: создаётся при открытии, при закрытии всё освобождается.
@MainActor
final class WindowHost: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    var onClose: (() -> Void)?
    private var content: AnyObject?   // владеет контролами и обработчиками, пока окно открыто

    func show(title: String, size: NSSize, content: AnyObject, view: NSView) {
        tearDown()
        // Окно не ниже содержимого: иначе длинные состояния (отклонённые права) прижимаются к краю.
        var size = size
        size.height = max(size.height, view.fittingSize.height)
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.delegate = self
        view.frame = NSRect(origin: .zero, size: size)
        w.contentView = view
        w.center()
        window = w
        self.content = content
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }

    private func tearDown() {
        guard let w = window else { return }
        w.delegate = nil
        w.contentView = nil
        w.close()
        window = nil
        content = nil
    }

    func windowWillClose(_ notification: Notification) { tearDown(); onClose?() }
}
