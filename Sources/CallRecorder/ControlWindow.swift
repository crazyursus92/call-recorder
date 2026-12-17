import AppKit

/// Компактное окно управления (процесс --control). Нужно, когда иконку в строке меню не видно:
/// всё состояние приходит от основного процесса, все команды уходят ему же.
@MainActor
final class ControlContent: NSObject {
    private let token: String
    private let showHint: Bool
    private let W: CGFloat = 360

    private var status: ControlStatus?
    private var statusLabel: NSTextField!
    private var errorLabel: NSTextField!
    private var toggleButton: NSButton!
    private(set) var splitButton: NSButton!
    private var autoCheck: NSButton!
    private var uploadLabel: NSTextField!
    private var uploadedLabel: NSTextField!
    private var retryButton: NSButton!
    private var hotkeyLabel: NSTextField!
    private var speakerAccess: SpeakerAccessView!
    private var observer: NSObjectProtocol?
    private var tick: Timer?
    private var root: NSScrollView?

    init(token: String, showHint: Bool) {
        self.token = token
        self.showHint = showHint
    }

    func makeView() -> NSView {
        var rows: [NSView] = []
        if showHint {
            let hint = UI.label("⚠︎ " + StatusItemVisibility.hint, size: 12, color: .systemOrange, wrap: true, width: W - 40)
            rows.append(hint)
        }
        statusLabel = UI.label("Подключение к приложению…", size: 15)
        statusLabel.font = .boldSystemFont(ofSize: 15)
        errorLabel = UI.label("", size: 11, color: .systemRed, wrap: true, width: W - 40)
        errorLabel.isHidden = true
        toggleButton = UI.button("Начать запись", self, #selector(toggle))
        toggleButton.keyEquivalent = "\r"
        toggleButton.isEnabled = false
        splitButton = UI.button("Новая встреча", self, #selector(split))
        splitButton.isHidden = true
        autoCheck = NSButton(checkboxWithTitle: "Автозапись", target: self, action: #selector(autoChanged))
        autoCheck.isEnabled = false
        uploadLabel = UI.label("Загрузка: —", size: 12, wrap: true, width: W - 40)
        uploadedLabel = UI.label("", size: 11, color: .secondaryLabelColor, wrap: true, width: W - 40)
        uploadedLabel.isHidden = true
        retryButton = UI.button("Повторить загрузку", self, #selector(retry))
        retryButton.isHidden = true
        let settings = UI.button("Настройки…", self, #selector(openSettings))
        let folder = UI.button("Открыть папку записей", self, #selector(openFolder))
        hotkeyLabel = UI.hint("Сочетания: " + HotKeys.help, width: W - 40)
        speakerAccess = SpeakerAccessView(width: W - 40, restart: { [weak self] in self?.send(.restart) })

        rows += [statusLabel, errorLabel, UI.hstack([toggleButton, splitButton], spacing: 10), autoCheck!,
                 uploadLabel, uploadedLabel, retryButton, UI.hstack([settings, folder]), hotkeyLabel,
                 speakerAccess!]
        let stack = UI.vstack(rows, spacing: 10)
        stack.setCustomSpacing(16, after: errorLabel)
        stack.setCustomSpacing(16, after: retryButton)
        let scroll = UI.scrollable(stack)
        root = scroll
        return scroll
    }

    /// Подписка на статус и первый запрос. Вызывается после показа окна.
    func connect() {
        guard !DiagnosticIsolation.isDisabled(.distributedObservers) else { return }
        observer = DistributedNotificationCenter.default().addObserver(forName: .controlStatus, object: nil,
                                                                       queue: .main) { [weak self] n in
            let s = ControlStatus(dictionary: n.userInfo)
            MainActor.assumeIsolated { if let s { self?.apply(s) } }
        }
        send(.requestStatus)
    }

    func disconnect() {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        observer = nil
        tick?.invalidate(); tick = nil
    }

    // MARK: Отрисовка

    func apply(_ s: ControlStatus) {
        status = s
        speakerAccess.update(canRestart: s.canRestart, granted: s.screenCaptureGranted)
        refreshStatusLine()
        toggleButton.title = s.isRecording ? "Остановить запись" : "Начать запись"
        toggleButton.isEnabled = s.canToggle
        splitButton.isHidden = !s.canSplit
        splitButton.isEnabled = s.canSplit
        autoCheck.isEnabled = true
        autoCheck.state = s.autoRecord ? .on : .off
        errorLabel.stringValue = s.error ?? ""
        errorLabel.isHidden = s.error == nil
        uploadLabel.stringValue = s.upload
        uploadedLabel.stringValue = s.uploaded.isEmpty ? "" : "Загружено: " + s.uploaded.reversed().joined(separator: ", ")
        uploadedLabel.isHidden = s.uploaded.isEmpty
        retryButton.isHidden = !s.canRetry
        hotkeyLabel.stringValue = s.hotkeys
            ? "Сочетания: " + HotKeys.help
            : "Сочетания: " + HotKeys.help + " (часть занята другим приложением)"
        // Секундный таймер только пока идёт запись и окно открыто.
        if s.isRecording, tick == nil {
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshStatusLine() }
            }
            RunLoop.main.add(t, forMode: .common)
            tick = t
        } else if !s.isRecording {
            tick?.invalidate(); tick = nil
        }
        fitWindow()
    }

    /// Высота окна по содержимому: с ошибкой, загрузками и доступом к экрану строк больше, чем в покое.
    /// Верхний край остаётся на месте; выше экрана не растём, дальше прокрутка.
    private func fitWindow() {
        guard let root, let window = root.window, let document = root.documentView else { return }
        document.layoutSubtreeIfNeeded()
        let limit = (window.screen ?? NSScreen.main).map { $0.visibleFrame.height - 40 } ?? 800
        let height = min(document.fittingSize.height, limit)
        let delta = height - window.contentRect(forFrameRect: window.frame).height
        guard abs(delta) > 1 else { return }
        var frame = window.frame
        frame.size.height += delta
        frame.origin.y -= delta
        window.setFrame(frame, display: true)
    }

    private func refreshStatusLine() {
        statusLabel.stringValue = status?.statusText() ?? "Подключение к приложению…"
        statusLabel.textColor = status?.isRecording == true ? .systemRed : .labelColor
    }

    // MARK: Команды

    private func send(_ cmd: ControlCommand, value: Bool? = nil) {
        DistributedNotificationCenter.default().postNotificationName(
            .controlCommand, object: nil,
            userInfo: ControlMessage(command: cmd, value: value).userInfo(token: token), deliverImmediately: true)
    }

    @objc private func toggle() { toggleButton.isEnabled = false; send(.toggleRecording) }
    @objc private func split() { splitButton.isEnabled = false; send(.splitRecording) }
    @objc private func autoChanged() { send(.setAutoRecord, value: autoCheck.state == .on) }
    @objc private func retry() { send(.retryUpload) }
    @objc private func openSettings() { send(.openSettings) }
    @objc private func openFolder() { send(.openFolder) }
}
