import AppKit
import SettingsBridge
import SwiftUI

/// Управление записью из библиотеки: состояние приходит от основного процесса (`control.status`),
/// команды уходят ему же (`control.command` с токеном, которым основной процесс запустил это окно).
@MainActor
final class RecorderCenter: ObservableObject {
    struct Status: Equatable {
        enum Phase: String { case recovering, idle, recording, saving }
        var phase: Phase
        var autoRecord: Bool
        var source: String?
        var startedAt: Date?
        var error: String?
        var upload: String
        var canRetry: Bool
        var supportsSplit: Bool
        var iconHidden: Bool
        /// Запись упёрлась в разрешение macOS: `microphone` или `systemAudio`.
        var permission: String? = nil
        var permissionNeedsRestart = false
        var supportsRestart = false

        init(phase: Phase, autoRecord: Bool, source: String? = nil, startedAt: Date? = nil, error: String? = nil,
             upload: String = "", canRetry: Bool = false, supportsSplit: Bool = true, iconHidden: Bool = false) {
            self.phase = phase; self.autoRecord = autoRecord; self.source = source; self.startedAt = startedAt
            self.error = error; self.upload = upload; self.canRetry = canRetry; self.supportsSplit = supportsSplit
            self.iconHidden = iconHidden
        }

        init?(dictionary d: [AnyHashable: Any]?) {
            guard let d, let raw = d["phase"] as? String, let phase = Phase(rawValue: raw) else { return nil }
            self.init(phase: phase, autoRecord: d["auto"] as? Bool ?? false, source: d["source"] as? String,
                      startedAt: (d["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
                      error: d["error"] as? String, upload: d["upload"] as? String ?? "",
                      canRetry: d["canRetry"] as? Bool ?? false, supportsSplit: d["supportsSplit"] as? Bool ?? false,
                      iconHidden: d["iconHidden"] as? Bool ?? false)
            permission = d["permission"] as? String
            permissionNeedsRestart = d["permissionNeedsRestart"] as? Bool ?? false
            supportsRestart = d["supportsRestart"] as? Bool ?? false
        }

        var canRestart: Bool { phase == .idle && supportsRestart }
        /// Название разрешения, как в Системных настройках, и ссылка на его раздел.
        var permissionTitle: String? {
            switch permission {
            case "microphone": return "Микрофон"
            case "systemAudio": return "Запись экрана и системного звука"
            default: return nil
            }
        }
        var permissionSettingsURL: URL? {
            switch permission {
            case "microphone": return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            case "systemAudio": return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")
            default: return nil
            }
        }

        var isRecording: Bool { phase == .recording }
        var canToggle: Bool { phase == .idle || phase == .recording }

        func elapsed(now: Date = Date()) -> String {
            let s = max(0, Int(now.timeIntervalSince(startedAt ?? now)))
            return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
        }

        var stateText: String {
            switch phase {
            case .recovering: return "Восстановление записей…"
            case .saving: return "Сохранение записи…"
            case .idle: return autoRecord ? "Ожидание звонка" : "Автозапись выключена"
            case .recording: return "Запись: \(source ?? "вручную")"
            }
        }
    }

    static let statusName = Notification.Name("org.aozhiganov.callrecorder.control.status")

    @Published private(set) var status: Status?
    /// Команда отправлена, ответа ещё нет: кнопку не нажать дважды.
    @Published private(set) var pending = false
    @Published var hintDismissed = false
    /// Команда ушла, а ответа за `ControlChannel.replyTimeout` нет: показываем это, а не молчим.
    @Published private(set) var noReply = false
    private var replyCheck: DispatchWorkItem?
    private var observer: NSObjectProtocol?
    private let token: String

    init(token: String = ProcessInfo.processInfo.environment[LibraryApp.tokenEnv] ?? "") { self.token = token }

    /// Без основного приложения (окно открыто отдельно) управлять нечем: панель не показывается.
    var isAvailable: Bool { status != nil }

    func connect() {
        guard !token.isEmpty, observer == nil else { return }
        let token = token
        observer = DistributedNotificationCenter.default().addObserver(forName: Self.statusName, object: nil, queue: .main) { [weak self] n in
            // Только своё приложение: у второй запущенной копии CallRecorder другой токен.
            guard ControlChannel.isOurs(n.userInfo, token: token) else { return }
            let s = Status(dictionary: n.userInfo)
            MainActor.assumeIsolated { if let s { self?.apply(s) } }
        }
        send("requestStatus")
    }

    func disconnect() {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        observer = nil
    }

    func apply(_ s: Status) {
        status = s
        pending = false
        noReply = false
        replyCheck?.cancel()
    }

    func toggle() { pending = true; send("toggleRecording"); expectReply() }
    func split() { pending = true; send("splitRecording"); expectReply() }

    /// Основной процесс отвечает состоянием на каждую команду. Нет ответа — кнопка снова доступна, а над списком объяснение.
    private func expectReply() {
        replyCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pending else { return }
                self.pending = false
                self.noReply = true
            }
        }
        replyCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + ControlChannel.replyTimeout, execute: check)
    }
    func setAutoRecord(_ on: Bool) { send("setAutoRecord", value: on) }
    func retry() { send("retryUpload") }
    func restart() { send("restart") }
    /// Окно снова активно (например, вернулись из Системных настроек): разрешение могло измениться.
    func refresh() { send("requestStatus") }
    func openSettings() { send("openSettings") }
    func openFolder() { send("openFolder") }

    private func send(_ cmd: String, value: Bool? = nil) {
        guard !token.isEmpty else { return }
        var info: [String: Any] = ["cmd": cmd, "token": token]
        if let value { info["value"] = value }
        DistributedNotificationCenter.default().postNotificationName(LibraryApp.controlCommand, object: nil,
                                                                     userInfo: info, deliverImmediately: true)
    }
}

/// Кнопка записи в тулбаре: красная точка и «Записать», во время записи — квадрат и таймер.
struct RecordToolbarButton: View {
    @ObservedObject var recorder: RecorderCenter

    var body: some View {
        if let s = recorder.status {
            Button { recorder.toggle() } label: {
                if s.isRecording {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Label { Text(s.elapsed(now: context.date)).monospacedDigit() } icon: {
                            Image(systemName: "stop.circle.fill").foregroundStyle(.red)
                        }
                    }
                } else {
                    Label { Text("Записать") } icon: { Image(systemName: "record.circle").foregroundStyle(.red) }
                }
            }
            .labelStyle(.titleAndIcon)
            .disabled(!s.canToggle || recorder.pending)
            .help(s.isRecording ? "Остановить запись (⌃⌥⌘R)" : "Начать запись (⌃⌥⌘R)")
            .accessibilityIdentifier("recordToggle")
        }
    }
}

/// Меню рядом с кнопкой записи: состояние, автозапись, загрузка в S3, настройки.
struct RecorderMenu: View {
    @ObservedObject var recorder: RecorderCenter

    var body: some View {
        if let s = recorder.status {
            Menu {
                Text(s.stateText)
                if s.isRecording, s.supportsSplit { Button("Новая встреча") { recorder.split() } }
                Toggle("Автозапись", isOn: Binding(get: { s.autoRecord }, set: { recorder.setAutoRecord($0) }))
                Divider()
                if !s.upload.isEmpty { Text(s.upload) }
                if s.canRetry { Button("Повторить загрузку") { recorder.retry() } }
                Divider()
                Button("Открыть папку записей") { recorder.openFolder() }
                Button("Настройки…") { recorder.openSettings() }
            } label: {
                Label(s.stateText, systemImage: s.autoRecord ? "dot.radiowaves.left.and.right" : "pause.circle")
            }
            .help(s.stateText + (s.upload.isEmpty ? "" : ". " + s.upload))
            .accessibilityIdentifier("recorderMenu")
        }
    }
}

/// Полоса над содержимым: ошибка записи или подсказка, что значок не поместился в строку меню.
struct RecorderBanner: View {
    @ObservedObject var recorder: RecorderCenter

    var body: some View {
        if let s = recorder.status {
            if let title = s.permissionTitle {
                permissionBar(s, title: title)
            } else if let error = s.error {
                bar("exclamationmark.triangle.fill", .red, error) { EmptyView() }
            } else if recorder.noReply {
                bar("exclamationmark.triangle.fill", .red,
                    "CallRecorder не ответил на нажатие. Закройте Библиотеку и откройте снова (⌃⌥⌘M). Если не поможет, перезапустите приложение из строки меню.") { EmptyView() }
            } else if s.iconHidden, !recorder.hintDismissed {
                bar("menubar.rectangle", .orange,
                    "Значок CallRecorder не поместился в строку меню. Записью можно управлять здесь, кнопкой «Записать» вверху, или ⌃⌥⌘R. Чтобы вернуть значок, ⌘-перетащите лишние значки из строки меню.") {
                    Button { recorder.hintDismissed = true } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel("Скрыть подсказку")
                }
            }
        }
    }

    /// Запись упёрлась в разрешение: что нужно, где включить и перезапуск, после которого macOS его применит.
    private func permissionBar(_ s: RecorderCenter.Status, title: String) -> some View {
        let text = s.permissionNeedsRestart
            ? "Разрешение «\(title)» выдано. macOS применит его после перезапуска CallRecorder."
            : "Для записи нужно разрешение «\(title)». Включите в нём CallRecorder, затем перезапустите приложение."
        return HStack(spacing: 12) {
            Image(systemName: "lock.shield").font(.title2).foregroundStyle(.orange).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(text).lineLimit(4)
                HStack(spacing: 8) {
                    if !s.permissionNeedsRestart, let url = s.permissionSettingsURL {
                        Button("Открыть Системные настройки") { NSWorkspace.shared.open(url) }
                    }
                    Button("Перезапустить CallRecorder") { recorder.restart() }
                        .disabled(!s.canRestart)
                        .help(s.canRestart ? "CallRecorder закроется и откроется снова вместе с Библиотекой" : "Сейчас идёт запись или сохранение")
                }
            }
            Spacer(minLength: 8)
        }
        .cardStyle()
        .padding(.horizontal, 16).padding(.top, 12)
        .accessibilityElement(children: .contain)
    }

    private func bar<Actions: View>(_ symbol: String, _ color: Color, _ text: String,
                                    @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundStyle(color).accessibilityHidden(true)
            Text(text).lineLimit(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 8)
            actions()
        }
        .cardStyle()
        .padding(.horizontal, 16).padding(.top, 12)
        .accessibilityElement(children: .contain)
    }
}
