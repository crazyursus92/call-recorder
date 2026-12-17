import AppKit
import UploadKit
import ProcessKit

/// Иконка в строке состояния и меню. Всё обновляется в menuNeedsUpdate; таймера в простое нет.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let controller: RecorderController
    private let statusItem: NSStatusItem
    private lazy var builder = StatusMenuBuilder(state: .init(), target: self, action: #selector(performCommand(_:)))
    private let onSettings: () -> Void
    private var processing = false
    private var processingQuery: Task<Bool, Never>?

    private var tickTimer: Timer?
    var onControl: (() -> Void)?
    var onLibrary: (() -> Void)?
    var onModels: (() -> Void)?
    var onUpdates: (() -> Void)?
    var updateStatus: (() -> UpdateStatus?)?

    /// Кнопка айтема пересекает хотя бы один экран (иначе система спрятала её за вырез/край).
    var isItemOnScreen: Bool {
        guard statusItem.isVisible else { return false }
        return StatusItemVisibility.isOnScreen(itemFrame: statusItem.button?.window?.frame,
                                               screens: NSScreen.screens.map(\.frame))
    }

    init(controller: RecorderController, onSettings: @escaping () -> Void) {
        self.controller = controller
        self.onSettings = onSettings
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        build()
        updateIcon()
        NotificationCenter.default.addObserver(forName: .recordingStateChanged, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateIcon()
                if self?.tickTimer != nil { self?.refresh() }
            }
        }
    }

    private func build() {
        builder.menu.delegate = self
        statusItem.menu = builder.menu
    }

    // MARK: Иконка

    func updateIcon() {
        guard let button = statusItem.button else { return }
        let recording = controller.isRecording
        button.image = recording ? Self.recordingImage : Self.idleImage
        button.toolTip = recording ? "Идёт запись звонка" : "Запись звонков"
    }

    private static let idleImage: NSImage = {
        let img = NSImage(systemSymbolName: "mic", accessibilityDescription: "Запись звонков")
            ?? NSImage(size: NSSize(width: 18, height: 18))
        img.isTemplate = true
        return img
    }()

    /// Красная точка нужна цветной, поэтому не template: микрофон рисуем цветом меню.
    private static let recordingImage: NSImage = {
        let size = NSSize(width: 20, height: 18)
        let mic = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Идёт запись")
        let img = NSImage(size: size, flipped: false) { rect in
            if let mic {
                let tinted = mic.withSymbolConfiguration(.init(paletteColors: [.labelColor])) ?? mic
                tinted.draw(in: NSRect(x: 0, y: 1, width: 14, height: 16))
            }
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.maxX - 8, y: rect.maxY - 9, width: 8, height: 8)).fill()
            return true
        }
        img.isTemplate = false
        return img
    }()

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }

    func menuWillOpen(_ menu: NSMenu) {
        updateProcessing()
        // В режиме отслеживания AppKit обновляем те же пункты, которые уже показаны.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
                self?.updateProcessing()
            }
        }
        RunLoop.main.add(timer, forMode: .eventTracking)
        tickTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        tickTimer?.invalidate()
        tickTimer = nil
        processingQuery?.cancel()
        processingQuery = nil
        processing = false
    }

    private func refresh() {
        let phase: StatusMenuBuilder.Phase
        switch controller.phase {
        case .recovering: phase = .recovering
        case .saving: phase = .saving
        case .idle: phase = processing ? .processing : .idle
        case .recording:
            let elapsed = controller.session.map { Int(Date().timeIntervalSince($0.startedAt)) } ?? 0
            phase = .recording(app: controller.session?.appName ?? "Вручную", elapsedSeconds: elapsed)
        }
        let (upload, retry) = controller.uploadDisabledReason.map { ($0, false) }
            ?? Self.uploadSummary(controller.uploadSnapshot())
        builder.apply(.init(phase: phase, autoRecord: AppSettings.autoRecord, uploadSummary: upload,
                            canRetryUpload: retry, error: controller.displayError,
                            modelsTitle: Self.modelsTitle(root: controller.root), updateTitle: updateStatus?()?.menuTitle))
    }

    private func updateProcessing() {
        guard processingQuery == nil, !DiagnosticIsolation.isActive else { return }
        let folders = [controller.recordingsRoot, AppSettings.previousRecordingsFolder()].compactMap { $0 }
        let query = Task.detached(priority: .utility) { Self.processingIsActive(in: folders) }
        processingQuery = query
        Task { [weak self] in
            let active = await query.value
            guard let self, !query.isCancelled, tickTimer != nil else { return }
            processingQuery = nil
            if processing != active { processing = active; refresh() }
        }
    }

    nonisolated static func processingIsActive(in folders: [URL]) -> Bool {
        folders.contains { folder in
            RecordingMigration.candidates(in: folder).contains { directory in
                guard !Task.isCancelled else { return false }
                let url = directory.appendingPathComponent("processing.json")
                let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                      values.isSymbolicLink != true, let size = values.fileSize, size < 65_536,
                      let state = try? ProcessingJSON.read(ProcessingState.self, from: url),
                      ProcessingStage.executable.contains(where: { state[$0].status == .running }) else { return false }
                // Замок проверяем последним и только у отмеченных: иначе меню могло бы помешать обработке его взять.
                let fd = open(directory.appendingPathComponent(".processing.lock").path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { return false }
                defer { close(fd) }
                return flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
            }
        }
    }

    /// Вызывается и при смене состояния обновления.
    func refreshUpdateItem() { builder.applyUpdate(updateStatus?()?.menuTitle) }

    /// Дешёвая проверка диска при открытии меню: есть ли у выбранной модели и у разделения собеседников комплект.
    /// Основной процесс не линкует LibraryKit, поэтому без него; полную проверку делает процесс обработки.
    nonisolated static func modelsTitle(root: URL) -> String {
        struct Settings: Decodable { var asr_model: String }
        let models = root.appendingPathComponent("models", isDirectory: true)
        var asr = "large-v3-turbo"
        let settings = models.appendingPathComponent("settings.json")
        if let size = try? settings.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 4096,
           let data = try? Data(contentsOf: settings), let saved = try? JSONDecoder().decode(Settings.self, from: data).asr_model,
           saved.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil {
            asr = saved
        }
        let fm = FileManager.default
        let installed = ["whisperkit/\(asr)", "fluidaudio/community-1"].allSatisfy { path in
            let folder = models.appendingPathComponent(path, isDirectory: true)
            let revisions = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            return revisions.contains { fm.fileExists(atPath: folder.appendingPathComponent($0 + "/inventory.json").path) }
        }
        return installed ? "Модели…" : "Модели… (не установлены)"
    }

    static func uploadSummary(_ items: [UploadItemStatus]) -> (String, Bool) {
        let active = items.filter { $0.state != .done }
        if active.isEmpty { return ("Загрузка: очередь пуста", false) }
        let failed = active.filter { $0.state == .failed || $0.state == .waitingRetry }
        if let bad = failed.first {
            let reason = bad.lastError.map { ": \($0.prefix(60))" } ?? ""
            return ("Загрузка: в очереди \(active.count), ошибка\(reason)", true)
        }
        if let cur = active.first(where: { $0.state == .uploading }), cur.bytesTotal > 0 {
            let pct = Int(Double(cur.bytesSent) / Double(cur.bytesTotal) * 100)
            return ("Загрузка: идёт, \(pct)%, в очереди \(active.count)", false)
        }
        return ("Загрузка: в очереди \(active.count)", false)
    }

    @objc private func performCommand(_ sender: NSMenuItem) {
        guard let command = StatusMenuBuilder.Command.from(sender) else { return }
        switch command {
        case .start:
            if controller.canStartManually { controller.toggleManually() }
            updateIcon()
        case .stop:
            if controller.isRecording { controller.toggleManually() }
            updateIcon()
        case .toggleAuto: controller.setAutoRecord(!AppSettings.autoRecord)
        case .split: controller.splitManually()
        case .retryUpload: controller.retryUpload()
        case .folder:
            if controller.checkStorage() { NSWorkspace.shared.open(controller.recordingsRoot) }
        case .library: onLibrary?()
        case .models: onModels?()
        case .control: onControl?()
        case .settings: onSettings()
        case .updates: onUpdates?()
        case .quit: NSApp.terminate(nil)
        }
    }
}

/// Структура меню создаётся один раз. Обновление меняет заголовки и доступность существующих пунктов.
@MainActor
final class StatusMenuBuilder {
    enum Phase: Equatable {
        case idle, processing, recovering, saving
        case recording(app: String, elapsedSeconds: Int)
    }

    struct State {
        var phase: Phase = .idle
        var autoRecord = true
        var uploadSummary: String? = "Загрузка: очередь пуста"
        var canRetryUpload = false
        var error: String?
        var modelsTitle = "Модели…"
        var updateTitle: String?
    }

    enum Command: String, CaseIterable {
        case start, stop, split, toggleAuto, retryUpload, folder, library, models, control, settings, updates, quit

        static func from(_ item: NSMenuItem) -> Self? {
            guard let value = item.representedObject as? String else { return nil }
            return Self(rawValue: value)
        }
    }

    let menu = NSMenu()
    private let header = NSMenuItem()
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let headerView: NSStackView
    private let toggle: NSMenuItem
    private let split: NSMenuItem
    private let auto: NSMenuItem
    private let uploadSeparator: NSMenuItem
    private let upload: NSMenuItem
    private let retry: NSMenuItem
    private let error: NSMenuItem
    private let models: NSMenuItem
    private let update: NSMenuItem
    private var headerSymbol = ""

    init(state: State, target: AnyObject?, action: Selector?) {
        menu.autoenablesItems = false
        let global: NSEvent.ModifierFlags = [.control, .option, .command]
        func item(_ title: String, _ symbol: String, _ command: Command? = nil, key: String = "",
                  modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            if command != nil {
                item.target = target
                item.action = action
            }
            item.representedObject = command?.rawValue
            item.isEnabled = command != nil
            Self.setSymbol(symbol, on: item)
            return item
        }

        let text = NSStackView(views: [title, subtitle])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        subtitle.lineBreakMode = .byTruncatingTail
        headerView = NSStackView(views: [icon, text])
        headerView.orientation = .horizontal
        headerView.spacing = 8
        headerView.alignment = .centerY
        headerView.edgeInsets = NSEdgeInsets(top: 6, left: 28, bottom: 6, right: 12)
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
        header.isEnabled = false
        header.view = headerView

        toggle = item("", "record.circle", .start, key: "r", modifiers: global)
        split = item("Новая встреча", "plus.rectangle", .split)
        auto = item("Автозапись", "clock.arrow.circlepath", .toggleAuto)
        uploadSeparator = .separator()
        upload = item("", "icloud.and.arrow.up")
        retry = item("Повторить загрузку сейчас", "arrow.clockwise", .retryUpload)
        error = item("", "exclamationmark.triangle")
        models = item("", "waveform", .models)
        update = item("", "arrow.down.circle", .updates)
        for row in [
            header, .separator(), toggle, split, auto, uploadSeparator, upload, retry, error, .separator(),
            item("Библиотека…", "books.vertical", .library, key: "l"),
            item("Открыть папку записей", "folder", .folder), models,
            item("Окно управления", "slider.horizontal.3", .control, key: "m", modifiers: global),
            item("Настройки…", "gearshape", .settings, key: ","), update, .separator(),
            item("Выход", "power", .quit, key: "q"),
        ] { menu.addItem(row) }
        apply(state)
    }

    func apply(_ state: State) {
        var recording = false
        var busy = false
        var source = ""
        let symbol: String
        let status: String
        switch state.phase {
        case .idle:
            status = state.autoRecord ? "Ожидание" : "Автозапись выключена"
            symbol = "mic"
        case .processing:
            status = "Обработка записи"
            symbol = "waveform"
        case .recovering:
            status = "Восстановление записей…"
            symbol = "arrow.clockwise"
            busy = true
        case .saving:
            status = "Сохранение записи…"
            symbol = "tray.and.arrow.down"
            busy = true
        case let .recording(app, elapsedSeconds):
            let seconds = max(0, elapsedSeconds)
            let duration = String(format: "%d:%02d", seconds / 60, seconds % 60)
            status = "Идёт запись · \(duration)"
            symbol = "record.circle.fill"
            source = app
            recording = true
        }
        if headerSymbol != symbol {
            headerSymbol = symbol
            Self.setSymbol(symbol, on: header)
            if recording, let image = header.image {
                header.image = image.withSymbolConfiguration(.init(paletteColors: [.systemRed]))
                header.image?.isTemplate = false
            }
            icon.image = header.image
        }
        if status != header.title || source != subtitle.stringValue {
            header.title = status
            title.stringValue = status
            subtitle.stringValue = source
            subtitle.isHidden = source.isEmpty
            let size = headerView.fittingSize
            headerView.setFrameSize(NSSize(width: min(size.width, 420), height: size.height))
        }
        let command = recording ? Command.stop : .start
        if Command.from(toggle) != command || toggle.title.isEmpty {
            toggle.representedObject = command.rawValue
            toggle.title = recording ? "Остановить запись" : "Начать запись"
            Self.setSymbol(recording ? "stop.circle" : "record.circle", on: toggle)
        }
        toggle.isEnabled = !busy
        split.isHidden = !recording
        auto.state = state.autoRecord ? .on : .off
        uploadSeparator.isHidden = state.uploadSummary == nil && !state.canRetryUpload && state.error == nil
        upload.isHidden = state.uploadSummary == nil
        upload.title = state.uploadSummary ?? ""
        retry.isHidden = !state.canRetryUpload
        error.isHidden = state.error == nil
        error.title = state.error.map { $0.count > 90 ? String($0.prefix(90)) + "…" : $0 } ?? ""
        error.toolTip = state.error
        models.title = state.modelsTitle
        applyUpdate(state.updateTitle)
    }

    func applyUpdate(_ title: String?) {
        update.isHidden = title == nil
        update.title = title ?? ""
    }

    private static func setSymbol(_ symbol: String, on item: NSMenuItem) {
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        #if compiler(>=6.4)
        if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
        #endif
    }
}
