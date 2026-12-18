import AppKit
import SwiftUI
import SettingsBridge

enum SettingsPane: String, CaseIterable, Identifiable {
    case recording, autorecord, speakers, processing, storage, s3, control, permissions, updates

    var id: Self { self }

    var title: String {
        switch self {
        case .recording: return "Запись"
        case .autorecord: return "Автозапись"
        case .speakers: return "Говорящие"
        case .processing: return "Расшифровка и модели"
        case .storage: return "Хранение"
        case .s3: return "S3"
        case .control: return "Управление"
        case .permissions: return "Разрешения"
        case .updates: return "Обновления"
        }
    }

    var icon: (symbol: String, color: Color) {
        switch self {
        case .recording: return ("mic.fill", .indigo)
        case .autorecord: return ("clock.arrow.circlepath", .blue)
        case .speakers: return ("person.2.fill", .purple)
        case .processing: return ("text.alignleft", .teal)
        case .storage: return ("externaldrive.fill", .gray)
        case .s3: return ("cloud.fill", .blue)
        case .control: return ("slider.horizontal.3", .indigo)
        case .permissions: return ("hand.raised.fill", .purple)
        case .updates: return ("arrow.clockwise", .teal)
        }
    }

    var keywords: String {
        switch self {
        case .recording: return "новая запись при смене встречи название окна показывать плашку записи индикатор запускать при входе"
        case .autorecord: return "автозапись звонков записывать автоматически приложения добавить удалить Zoom Телемост задержка старта задержка остановки исключения bundle ID"
        case .speakers: return "определять говорящих Zoom Телемост моё имя в звонках участники сохранять отладочные снимки трекера разрешить запись экрана перезапуск"
        case .processing: return "обрабатывать только от сети питание не обрабатывать во время записи модель для расшифровки Whisper разделение собеседников Community-1 разбор встреч автоматически сервис Claude Code Codex ChatGPT Ollama локальная модель Anthropic OpenAI API ключ"
        case .storage: return "текущая папка каталог выбрать по умолчанию перенести существующие записи хранить загруженные записи локальное хранение удаление срок"
        case .s3: return "выгружать в s3 выгрузка бакет облако эндпойнт регион префикс path-style access key id secret key ключ сохранить проверить подключение"
        case .control: return "API для программ скопировать токен разрешить управление ссылками callrecorder публиковать статус для виджетов"
        case .permissions: return "права микрофон запись системного звука запись экрана универсальный доступ запросить открыть настройки обновить статус"
        case .updates: return "версия сборка проверять автоматически последняя проверка что нового проверить обновления обновить приложение"
        }
    }

    func matches(_ query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy {
            "\(title) \(keywords)".localizedStandardContains(String($0))
        }
    }
}

struct SettingsRoot: View {
    @ObservedObject var model: SettingsWindowModel
    var offscreen = false
    var snapshotColor: ColorScheme?
    var inlineModelPicker = false
    @FocusState private var searchFocused: Bool

    private var pane: Binding<SettingsPane?> {
        Binding(get: { model.pane }, set: { if let value = $0, model.pane != value { model.pane = value } })
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    let darkSnapshot = offscreen && snapshotColor == .dark
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(darkSnapshot ? Color.white.opacity(0.7) : Color.secondary)
                        .accessibilityHidden(true)
                    TextField("Поиск", text: $model.query,
                              prompt: Text("Поиск").foregroundStyle(darkSnapshot ? Color.white.opacity(0.7) : Color.secondary))
                        .foregroundStyle(darkSnapshot ? Color.white : Color.primary)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .accessibilityIdentifier("settings.search")
                    if !model.query.isEmpty {
                        Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Очистить поиск")
                            .accessibilityIdentifier("settings.clearSearch")
                    }
                }
                .padding(8)
                .background {
                    RoundedRectangle(cornerRadius: 8).fill(offscreen && snapshotColor == .dark
                                                            ? AnyShapeStyle(Color.white.opacity(0.10)) : AnyShapeStyle(.quaternary))
                }
                .padding(.horizontal, 12)

                List(SettingsPane.allCases.filter { $0.matches(model.query) }, selection: pane) { section in
                    Button {
                        if model.pane != section { model.pane = section }
                    } label: {
                        Label {
                            Text(section.title)
                                .foregroundStyle(offscreen && (model.pane == section || snapshotColor == .dark) ? Color.white : Color.primary)
                        } icon: {
                            Image(systemName: section.icon.symbol)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 24, height: 24)
                                .background(section.icon.color.gradient, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .tag(section)
                    .accessibilityIdentifier("pane.\(section.rawValue)")
                }
                .listStyle(.sidebar)
                .overlay {
                    if !SettingsPane.allCases.contains(where: { $0.matches(model.query) }) {
                        Text("Ничего не найдено").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.top, 8)
            .navigationSplitViewColumnWidth(min: 208, ideal: 232, max: 288)
            .onChange(of: model.query) { _, value in
                guard !value.isEmpty, model.pane.matches(value) != true,
                      let match = SettingsPane.allCases.first(where: { $0.matches(value) }) else { return }
                model.pane = match
            }
        } detail: {
            let selected = model.pane
            VStack(spacing: 0) {
                Text(selected.title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                SettingsForm(pane: selected, model: model, inlineModelPicker: inlineModelPicker)
                    .id(selected)
                    // Grouped Form provides its own 20 pt margins on both sides.
                    .frame(maxWidth: 720)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: model.searchRequest) { searchFocused = true }
    }
}

@MainActor
final class SettingsWindowModel: ObservableObject {
    @Published var pane: SettingsPane
    @Published var query = ""
    @Published var searchRequest = 0
    @Published private(set) var state = SettingsState()
    @Published var s3 = SettingsS3Fields()
    @Published var secret = ""
    /// Новый ключ API разбора: только до нажатия «Сохранить», в состоянии окна не хранится.
    @Published var analysisKey = ""
    weak var secretField: NSTextField?

    private let call: SettingsCall

    init(pane: SettingsPane, call: SettingsCall) {
        self.pane = pane
        self.call = call
    }

    func connect(events: SettingsEventCallback) {
        send(.connect, events: events)
        s3 = state.s3
    }

    func receive(_ event: SettingsEvent) {
        switch event {
        case .state(let state): self.state = state
        case .showUpdates:
            query = ""
            pane = .updates
        case .showS3:
            query = ""
            pane = .s3
        }
    }

    func send(_ command: SettingsCommand, events: SettingsEventCallback? = nil) {
        guard let data = try? JSONEncoder().encode(command),
              let response = String(decoding: data, as: UTF8.self).withCString({ call($0, events) }) else { return }
        defer { free(response) }
        guard let reply = try? JSONDecoder().decode(SettingsReply.self, from: Data(String(cString: response).utf8))
        else { return }
        state = reply.state
        if reply.savedS3 {
            secret = ""
            s3 = reply.state.s3
        }
    }
}

@MainActor
final class SettingsApplication: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static weak var current: SettingsApplication?
    private static let events: SettingsEventCallback = { json in
        MainActor.assumeIsolated {
            if let event = try? JSONDecoder().decode(SettingsEvent.self, from: Data(String(cString: json).utf8)) {
                current?.model.receive(event)
            }
        }
    }

    let model: SettingsWindowModel
    private let appearance: NSAppearance?
    private let snapshot: URL?
    private let checkControls: Bool
    var window: NSWindow?
    var probeClosing = false
    var probeClipboard: (() -> String?)?
    private var keyMonitor: Any?

    private init(pane: SettingsPane, call: SettingsCall, appearance: NSAppearance?, snapshot: URL?, checkControls: Bool) {
        model = SettingsWindowModel(pane: pane, call: call)
        self.appearance = appearance
        self.snapshot = snapshot
        self.checkControls = checkControls
    }

    static func run(arguments: [String], call: SettingsCall) -> Int32 {
        var pane = SettingsPane.recording
        var appearance: NSAppearance?
        var snapshot: URL?
        var checkControls = false
        var options = arguments.dropFirst().makeIterator()
        while let option = options.next() {
            switch option {
            case "--updates": pane = .updates
            case "--check-controls": checkControls = true
            case "--pane":
                guard let value = options.next(),
                      let section = SettingsPane(rawValue: value)
                        ?? SettingsPane.allCases.first(where: { $0.title.localizedCaseInsensitiveCompare(value) == .orderedSame }) else {
                    return invalidArguments()
                }
                pane = section
            case "--snapshot":
                guard let path = options.next(), !path.isEmpty, !path.hasPrefix("--") else { return invalidArguments() }
                snapshot = URL(fileURLWithPath: path)
            case "--appearance":
                guard let value = options.next(), ["light", "dark"].contains(value) else { return invalidArguments() }
                appearance = NSAppearance(named: value == "dark" ? .darkAqua : .aqua)
            default: return invalidArguments()
            }
        }
        guard !checkControls || snapshot != nil else { return invalidArguments() }
        let app = NSApplication.shared
        if snapshot != nil { LibraryApp.forceActiveAppearance() }
        let delegate = SettingsApplication(pane: pane, call: call, appearance: appearance, snapshot: snapshot,
                                           checkControls: checkControls)
        current = delegate
        app.delegate = delegate
        DockPresence.window(automated: snapshot != nil).apply(to: app)
        if snapshot != nil {
            app.finishLaunching()
            delegate.start()
        }
        withExtendedLifetime(delegate) { app.run() }
        return 0
    }

    private static func invalidArguments() -> Int32 {
        let sections = SettingsPane.allCases.map(\.rawValue).joined(separator: "|")
        let usage = "CallRecorder --settings [--updates | --pane \(sections)] [--snapshot <png>] [--appearance light|dark]\n"
        FileHandle.standardError.write(Data(usage.utf8))
        return 2
    }

    func applicationDidFinishLaunching(_ notification: Notification) { start() }

    private func start() {
        guard window == nil else { return }
        NSApp.appearance = appearance
        model.connect(events: Self.events)
        let offscreen = snapshot != nil && NSScreen.main == nil
        let color: ColorScheme? = appearance.map { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light }
        let root = SettingsRoot(model: model, offscreen: offscreen, snapshotColor: color,
                                inlineModelPicker: checkControls && offscreen)
        let view = snapshot == nil ? AnyView(root) : AnyView(root.preferredColorScheme(color).environment(\.appearsActive, true))
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        let size = NSSize(width: 840, height: snapshot != nil && model.pane == .autorecord ? 752 : 708)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let rect = NSRect(origin: .zero, size: size)
        let window: NSWindow
        if snapshot != nil, NSScreen.main == nil {
            window = SettingsSnapshotWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: true)
        } else {
            window = NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        }
        window.appearance = appearance
        window.contentViewController = host
        window.title = "Настройки CallRecorder"
        window.titlebarAppearsTransparent = true
        window.setContentSize(size)
        window.contentMinSize = NSSize(width: 720, height: 500)
        window.delegate = self
        if NSScreen.main != nil { window.center() }
        self.window = window
        window.makeKeyAndOrderFront(nil)
        if snapshot != nil { window.orderFrontRegardless() }
        NSApp.activate()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.window === window || (checkControls && event.windowNumber == window.windowNumber),
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else { return event }
            switch event.charactersIgnoringModifiers {
            case "f": model.searchRequest += 1
            case "w": window.performClose(nil)
            case "v": if !pasteSecret(in: window) { return event }
            default: return event
            }
            return nil
        }

        if let snapshot {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self else { return }
                if checkControls {
                    Task { await SettingsControlProbe.run(in: self, snapshot: snapshot) }
                } else {
                    capture(snapshot)
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func pasteSecret(in window: NSWindow) -> Bool {
        guard let editor = model.secretField?.currentEditor() as? NSTextView,
              editor === window.firstResponder else { return false }
        let clipboard = probeClipboard ?? { NSPasteboard.general.string(forType: .string) }
        guard let value = clipboard() else { return false }
        let range = editor.selectedRange()
        guard editor.shouldChangeText(in: range, replacementString: value) else { return true }
        editor.replaceCharacters(in: range, with: value)
        editor.setSelectedRange(NSRange(location: range.location + value.utf16.count, length: 0))
        editor.didChangeText()
        return true
    }

    func capture(_ path: URL) {
        guard let window else { return }
        window.makeFirstResponder(nil)
        let image = CGWindowID(exactly: window.windowNumber).flatMap { id in
            CGWindowListCreateImage(.null, .optionIncludingWindow, id, [.boundsIgnoreFraming, .bestResolution])
        }
        do {
            let bitmap: NSBitmapImageRep
            if let image, image.height >= Int(window.contentLayoutRect.height), image.width >= Int(window.contentLayoutRect.width) {
                bitmap = NSBitmapImageRep(cgImage: image)
            } else if let frame = window.contentView?.superview, frame.bounds.height >= 500 {
                bitmap = try self.bitmap(of: frame)
            } else if NSScreen.main == nil {
                let content = NSHostingView(rootView: SettingsRoot(model: model, offscreen: true).environment(\.appearsActive, true)
                    .frame(width: 840, height: 708).background(.background))
                content.appearance = appearance
                content.frame = NSRect(x: 0, y: 0, width: 840, height: 708)
                bitmap = try self.bitmap(of: content)
            } else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: path, options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("Не удалось сохранить снимок: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private func bitmap(of content: NSView) throws -> NSBitmapImageRep {
        content.layoutSubtreeIfNeeded()
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            throw CocoaError(.fileWriteUnknown)
        }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        return bitmap
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if window != nil { model.send(.refreshPermissions) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let window { commitEdits(in: window) }
        if probeClosing {
            guard model.state.ownNames == "Final" else {
                FileHandle.standardError.write(Data("Последнее значение не дошло до хоста.\n".utf8))
                exit(1)
            }
            FileHandle.standardOutput.write(Data("⌘W закрыл окно после последнего ввода.\n".utf8))
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        commitEdits(in: sender)
        return true
    }

    private func commitEdits(in window: NSWindow) {
        if model.pane == .autorecord, let editor = window.firstResponder as? NSTextView, !editor.isFieldEditor,
           model.state.exclusions != editor.string {
            model.send(.exclusions(editor.string))
        }
        window.makeFirstResponder(nil)
        model.send(.flush)
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}


private final class SettingsSnapshotWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
