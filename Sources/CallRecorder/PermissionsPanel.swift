import AppKit
import CaptureKit
import DetectKit
import SettingsBridge

/// Раздел «Права»: состояние, запрос, переход в Системные настройки. Освобождается вместе с окном.
@MainActor
final class PermissionsPanel: NSObject {
    let view: NSStackView
    private let width: CGFloat
    private let state: (SettingsPermission) -> SettingsAccess
    private var rows: [Row] = []
    private var observer: NSObjectProtocol?

    private struct Row {
        let icon: NSImageView
        let state: NSTextField
        let request: NSButton
    }

    init(width: CGFloat, state: @escaping (SettingsPermission) -> SettingsAccess = SettingsPermissionSystem.state) {
        self.width = width
        self.state = state
        view = UI.vstack([], spacing: 12)
        super.init()
        add("Микрофон", "Ваш голос (дорожка mic)", #selector(reqMic), "Privacy_Microphone")
        add("Запись системного звука", "Голоса собеседников (дорожка system)", #selector(reqSystem), "Privacy_AudioCapture")
        add("Универсальный доступ", "Необязательно: заголовки окон для названия записи", #selector(reqAX), "Privacy_Accessibility")
        view.addArrangedSubview(UI.button("Обновить статус", self, #selector(refreshAction)))
        refresh()
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private var panes: [NSButton: String] = [:]

    private func add(_ title: String, _ hint: String, _ req: Selector, _ pane: String) {
        let icon = NSImageView()
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let state = UI.label("", size: 11, color: .secondaryLabelColor, wrap: true, width: width - 260)
        let request = UI.button("Запросить", self, req)
        let open = UI.button("Открыть настройки", self, #selector(openPane(_:)))
        panes[open] = pane
        let text = UI.vstack([UI.label(title), UI.hint(hint, width: width - 260), state], spacing: 2)
        let row = UI.hstack([icon, text, NSView(), request, open], spacing: 10)
        row.alignment = .top
        view.addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        rows.append(Row(icon: icon, state: state, request: request))
    }

    func refresh() {
        let states = [SettingsPermission.microphone, .systemAudio, .accessibility].map(state)
        for (row, s) in zip(rows, states) {
            let ok = s == .granted
            row.icon.image = NSImage(systemSymbolName: ok ? "checkmark.circle.fill" : "exclamationmark.circle",
                                     accessibilityDescription: nil)
            row.icon.contentTintColor = ok ? .systemGreen : .systemOrange
            row.state.stringValue = Self.text(s)
            row.request.isHidden = ok || s == .denied
        }
    }

    private static func text(_ s: SettingsAccess) -> String {
        switch s {
        case .granted: return "Выдано"
        case .denied: return "Отклонено — включите вручную в Системных настройках"
        case .notDetermined: return "Не запрошено"
        case .unknown: return "Статус неизвестен (проверится при первой записи)"
        }
    }

    @objc private func reqMic() { Task { _ = await AudioPermissions.requestMicrophone(); refresh() } }
    @objc private func reqSystem() { Task { _ = await AudioPermissions.requestSystemAudio(); refresh() } }
    @objc private func reqAX() { _ = WindowInfo.accessibilityTrusted(prompt: true); refresh() }
    @objc private func refreshAction() { refresh() }
    @objc private func openPane(_ sender: NSButton) {
        guard let anchor = panes[sender],
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }
}

@MainActor
enum SettingsPermissionSystem {
    static func state(_ permission: SettingsPermission) -> SettingsAccess {
        switch permission {
        case .microphone: return SettingsAccess(rawValue: AudioPermissions.microphone().rawValue) ?? .unknown
        case .systemAudio: return SettingsAccess(rawValue: AudioPermissions.systemAudio().rawValue) ?? .unknown
        case .accessibility: return WindowInfo.accessibilityTrusted(prompt: false) ? .granted : .notDetermined
        case .screen: return SpeakerPermission.granted ? .granted : .notDetermined
        }
    }

    static func request(_ permission: SettingsPermission) async {
        switch permission {
        case .microphone: _ = await AudioPermissions.requestMicrophone()
        case .systemAudio: _ = await AudioPermissions.requestSystemAudio()
        case .accessibility: _ = WindowInfo.accessibilityTrusted(prompt: true)
        case .screen: SpeakerPermission.request()
        }
    }

    static func open(_ permission: SettingsPermission) {
        let anchor: String
        switch permission {
        case .microphone: anchor = "Privacy_Microphone"
        case .systemAudio: anchor = "Privacy_AudioCapture"
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screen: anchor = "Privacy_ScreenCapture"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
