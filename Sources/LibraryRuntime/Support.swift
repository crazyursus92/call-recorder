import AppKit
import LibraryKit
import SwiftUI
import UniformTypeIdentifiers

enum Palette {
    static let colors: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .indigo, .gray]
    static func color(_ i: Int) -> Color { colors[((i % colors.count) + colors.count) % colors.count] }
}

extension StatusTone {
    var color: Color {
        switch self {
        case .neutral: return .secondary
        case .progress: return .blue
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}

enum DateText {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM, HH:mm"
        return f
    }()
    private static let full: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "EEEE, d MMMM yyyy, HH:mm"
        return f
    }()
    static func short(_ d: Date) -> String { formatter.string(from: d) }
    static func long(_ d: Date) -> String { full.string(from: d) }
}

/// Прокрутка колесом/трекпадом над областью: пользователь сам листает расшифровку — перестаём следить за плеером.
struct ScrollWatcher: NSViewRepresentable {
    var onUserScroll: () -> Void

    func makeNSView(context: Context) -> WatchView { WatchView() }
    func updateNSView(_ view: WatchView, context: Context) { view.handler = onUserScroll }

    final class WatchView: NSView {
        var handler: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window === self.window, event.scrollingDeltaY != 0 else { return event }
                if self.bounds.contains(self.convert(event.locationInWindow, from: nil)) { self.handler?() }
                return event
            }
        }
        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Выходы окна в систему: панели файлов, буфер обмена и Finder. Проверка нажатий подставляет свои,
/// чтобы не открывать чужих окон и не трогать буфер пользователя.
@MainActor
struct SystemActions {
    static var current = SystemActions()

    var pasteboard: () -> NSPasteboard = { .general }
    var audioFiles: () -> [URL] = {
        let panel = NSOpenPanel()
        panel.title = "Загрузить аудиофайл"
        panel.prompt = "Загрузить"
        panel.allowedContentTypes = [.audio, .movie]
        panel.allowsMultipleSelection = true
        return panel.runModal() == .OK ? panel.urls : []
    }
    var saveMarkdown: (_ suggested: String) -> URL? = { name in
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
    var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var openFile: (URL) -> Void = { NSWorkspace.shared.open($0) }

    func copy(_ text: String) {
        let board = pasteboard()
        board.clearContents()
        board.setString(text, forType: .string)
    }
}
