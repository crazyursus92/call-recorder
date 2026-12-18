import AppKit
import SettingsBridge
import SwiftUI

struct SettingsForm: View {
    let pane: SettingsPane
    @ObservedObject var model: SettingsWindowModel
    let inlineModelPicker: Bool
    private var state: SettingsState { model.state }

    var body: some View {
        Form {
            switch pane {
            case .recording: recording
            case .autorecord: autorecord
            case .speakers: speakers
            case .processing: processing
            case .storage: storage
            case .s3: s3
            case .control: control
            case .permissions: permissions
            case .updates: updates
            }
        }
        .formStyle(.grouped)
    }

    private var recording: some View {
        Group {
            Section("Во время звонка") {
                toggle("Новая запись при смене встречи", .split, detail: "Название окна определяет, когда начать новую запись.")
                toggle("Показывать плашку записи", .badge,
                       detail: "Плашка видна у края экрана. ⌃⌥⌘H скрывает её до конца текущей записи.")
                toggle("Записывать экран", .recordScreen,
                       detail: "Видео основного экрана (5 кадров в секунду) сохраняется рядом со звуком. Нужно разрешение «Запись экрана». Видео остаётся на этом Mac и в S3 не выгружается.")
            }
            Section("Запуск приложения") {
                toggle("Запускать при входе", .launch, detail: "Открывать CallRecorder при входе в macOS.")
                notice(state.recordingNotice)
            }
        }
    }

    private var autorecord: some View {
        Group {
            Section {
                toggle("Автозапись звонков", .autoRecord)
            }
            Section {
                ForEach(state.apps) { app in
                    HStack(spacing: 8) {
                        Toggle(isOn: binding({ app.isEnabled }) { .enableApp(app.id, $0) }) {
                            row(app.title, app.id)
                        }
                        .accessibilityIdentifier("app.\(app.id)")
                        if !app.isBuiltIn {
                            Button(role: .destructive) { model.send(.removeApp(app.id)) } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.red)
                            .accessibilityLabel("Удалить \(app.title)")
                            .accessibilityIdentifier("remove.\(app.id)")
                        }
                    }
                }
                button("Добавить приложение…", "addApp", .addApp)
                notice(state.appsNotice)
            } header: {
                Text("Записывать автоматически")
            } footer: {
                hint("Остальные приложения можно записывать вручную (⌃⌥⌘R).")
            }
            Section("Задержки") {
                delay("Задержка старта", id: "startDelay", value: binding({ state.startDelay }, SettingsCommand.startDelay),
                      range: 3...5, step: 1)
                delay("Задержка остановки", id: "stopDelay", value: binding({ state.stopDelay }, SettingsCommand.stopDelay),
                      range: 30...60, step: 5)
            }
            Section {
                TextEditor(text: binding({ state.exclusions }, SettingsCommand.exclusions))
                    .font(.body.monospaced())
                    .frame(minHeight: 40, idealHeight: 56)
                    .accessibilityLabel("Исключения")
                    .accessibilityIdentifier("exclusions")
            } header: {
                Text("Исключения")
            } footer: {
                hint("Один bundle ID, префикс или имя приложения на строку. Исключения действуют поверх списка автозаписи.")
            }
        }
    }

    private var speakers: some View {
        Group {
            Section("Определение говорящих") {
                toggle("Определять говорящих", .speakers, detail: "Поддерживаются Zoom и Яндекс Телемост.")
                LabeledContent("Запись экрана", value: access(.screen).title)
                if access(.screen) != .granted {
                    button("Разрешить запись экрана…", "request.screen", .requestPermission(.screen))
                }
                if state.screenRestartHint {
                    hint("Выдали право? Перезапустите CallRecorder.")
                }
                LabeledContent("Моё имя в звонках") {
                    SettingsTextField(text: binding({ state.ownNames }, SettingsCommand.ownNames),
                                      title: "Моё имя в звонках", id: "ownNames",
                                      prompt: "Иван Петров, Ivan Petrov", secure: false)
                        .frame(minWidth: 140, idealWidth: 300, maxWidth: 300)
                }
                hint("Перечислите варианты имени через запятую. Изменения настроек трекера действуют со следующего звонка.")
            }
            Section("Диагностика") {
                toggle("Сохранять отладочные снимки трекера", .speakerDebug, detail: "Снимки хранятся на этом Mac два дня.")
            }
        }
    }

    private var processing: some View {
        Group {
            Section("Обработка записей") {
                toggle("Обрабатывать только от сети", .acOnly)
                toggle("Не обрабатывать во время записи", .avoidRecording)
            }
            Section {
                toggle("Разбирать встречи автоматически", .autoAnalysis,
                       detail: "После расшифровки текст встречи уходит в выбранный сервис, и вкладки «Резюме», «Задачи» и «Договорённости» заполняются сами.")
                Picker("Сервис разбора", selection: binding({ state.analysisService }, SettingsCommand.analysisService)) {
                    ForEach(AnalysisSettings.services, id: \.id) { Text($0.title).tag($0.id) }
                }
                .accessibilityIdentifier("analysisService")
                analysisServiceDetails
                notice(state.analysisNotice)
            } header: {
                Text("Разбор встреч")
            } footer: {
                hint("Выбранный сервис используется и для кнопки «Разобрать». Уже разобранные встречи повторно не отправляются, пока не изменится расшифровка.")
            }
            Section {
                if inlineModelPicker {
                    modelPicker.pickerStyle(.radioGroup)
                } else {
                    modelPicker
                }
                LabeledContent("Разделение собеседников", value: "Community-1")
                button("Модели…", "openModels", .openModels)
                notice(state.processingNotice)
            } header: {
                Text("Модели")
            } footer: {
                hint("Выбранная модель используется для новых расшифровок и полной повторной обработки.")
            }
        }
    }

    /// Что нужно выбранному сервису: программа по подписке, адрес и модель Ollama или ключ и модель API.
    @ViewBuilder private var analysisServiceDetails: some View {
        switch state.analysisService {
        case "claude-code":
            hint("Нужна программа Claude Code с входом по подписке (команда claude в Терминале).")
        case "codex-cli":
            hint("Нужна программа Codex с входом по подписке ChatGPT (команда codex login в Терминале).")
        case "ollama":
            textRow("Адрес Ollama", id: "analysis.ollamaURL", text: binding({ state.ollamaURL }, SettingsCommand.ollamaURL),
                    prompt: AnalysisSettings.defaultOllamaURL)
            textRow("Модель", id: "analysis.ollamaModel", text: binding({ state.ollamaModel }, SettingsCommand.ollamaModel),
                    prompt: "первая установленная")
            hint("Расшифровка не покидает этот Mac, если Ollama запущена на нём. Установите Ollama и скачайте модель командой ollama pull. Длинные встречи требуют много памяти.")
        default:
            let service = state.analysisService
            let isAnthropic = service == "anthropic-api"
            textRow("Модель", id: "analysis.model.\(service)",
                    text: binding({ isAnthropic ? state.anthropicModel : state.openAIModel }) {
                        SettingsCommand.analysisModel(service: service, model: $0)
                    },
                    prompt: isAnthropic ? AnalysisSettings.defaultAnthropicModel : AnalysisSettings.defaultOpenAIModel)
            LabeledContent("Ключ API") {
                HStack(spacing: 8) {
                    SettingsTextField(text: $model.analysisKey, title: "Ключ API", id: "analysis.key",
                                      prompt: state.analysisKeys[service] == true ? "Сохранён" : nil,
                                      secure: true)
                        .frame(minWidth: 140, idealWidth: 220, maxWidth: 220)
                    Button("Сохранить") {
                        model.send(.saveAnalysisKey(service: service, key: model.analysisKey))
                        model.analysisKey = ""
                    }
                    .disabled(model.analysisKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("analysis.saveKey")
                    if state.analysisKeys[service] == true {
                        Button("Удалить") { model.send(.saveAnalysisKey(service: service, key: "")) }
                            .accessibilityIdentifier("analysis.deleteKey")
                    }
                }
            }
            hint("Ключ хранится в Связке ключей этого Mac. Оплата — по тарифу \(isAnthropic ? "Anthropic" : "OpenAI") за использование API.")
        }
    }

    private func textRow(_ title: String, id: String, text: Binding<String>, prompt: String) -> some View {
        LabeledContent(title) {
            SettingsTextField(text: text, title: title, id: id, prompt: prompt, secure: false)
                .frame(minWidth: 140, idealWidth: 300, maxWidth: 300)
        }
    }

    private var modelPicker: some View {
        Picker("Модель для расшифровки", selection: binding({ state.selectedModel }, SettingsCommand.selectModel)) {
            ForEach(state.models) { Text($0.title).tag($0.id) }
        }
        .accessibilityIdentifier("selectedModel")
    }

    private var storage: some View {
        Group {
            Section {
                LabeledContent("Текущая папка") {
                    Text(state.folder).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
                HStack(spacing: 8) {
                    button("Выбрать…", "chooseFolder", .chooseFolder)
                        .disabled(state.folderLocked || state.migrating)
                    button("По умолчанию", "defaultFolder", .defaultFolder)
                        .disabled(state.folderLocked || state.migrating || !state.hasCustomFolder)
                }
                button(state.migrationCount == 0 ? "Перенести существующие записи"
                       : "Перенести существующие записи (\(state.migrationCount))", "migrate", .migrate)
                    .disabled(state.folderLocked || state.migrating || state.migrationCount == 0)
                notice(state.folderNotice)
            } header: {
                Text("Папка записей")
            } footer: {
                if state.folderLocked {
                    hint("Папка задана переменной окружения CALLRECORDER_HOME.")
                } else {
                    hint("Новые записи сохраняются в выбранную папку. Сделанные ранее остаются на месте до переноса.")
                }
            }
            Section("Хранение на этом Mac") {
                Stepper(value: binding({ state.retentionDays }, SettingsCommand.retentionDays), in: 0...365) {
                    LabeledContent("Хранить загруженные записи", value: "\(state.retentionDays) дн.")
                }
                .accessibilityIdentifier("retentionDays")
            }
        }
    }

    private var s3: some View {
        Group {
            Section("Выгрузка") {
                toggle("Выгружать в S3", .upload,
                       detail: "Когда выгрузка выключена, записи остаются на этом Mac, а очередь приостанавливается.")
                if state.uploadNeedsConfiguration {
                    hint("Для начала выгрузки заполните эндпойнт, бакет и ключи.")
                }
            }
            Section("Хранилище") {
                s3Field("Эндпойнт", id: "endpoint", text: $model.s3.endpoint, prompt: "https://s3.example.com")
                s3Field("Регион", id: "region", text: $model.s3.region, prompt: "us-east-1")
                s3Field("Бакет", id: "bucket", text: $model.s3.bucket)
                s3Field("Префикс", id: "prefix", text: $model.s3.prefix, prompt: "calls")
                Toggle("Path-style", isOn: $model.s3.pathStyle)
                    .accessibilityIdentifier("s3.pathStyle")
            }
            Section {
                s3Field("Access Key ID", id: "accessKey", text: $model.s3.accessKey)
                s3Field("Secret Key", id: "secret", text: $model.secret,
                        prompt: state.hasS3Secret ? "Сохранён · оставьте пустым" : nil, secure: true)
                HStack(spacing: 8) {
                    Button("Сохранить") { saveS3(test: false) }
                        .accessibilityIdentifier("saveS3")
                    Button(state.testingS3 ? "Проверяю…" : "Проверить подключение") { saveS3(test: true) }
                        .accessibilityIdentifier("testS3")
                }
                .disabled(state.testingS3)
                notice(state.s3Notice)
            } header: {
                Text("Ключ доступа")
            } footer: {
                hint("Ключ хранится в Связке ключей.")
            }
            Section {
                HStack(spacing: 8) {
                    button("Скопировать ключ резервной копии", "copyBackupKey", .copyBackupKey)
                    button("Восстановить из файла…", "restoreVoices", .restoreVoices)
                }
                notice(state.backupNotice)
            } header: {
                Text("Люди и голоса")
            } footer: {
                hint("Расшифровки и карточки людей уходят в S3 рядом с записями, отпечатки голосов — зашифрованным файлом people/voices.sqlite.enc. Сохраните ключ в менеджере паролей: без него копию не открыть.")
            }
        }
    }

    private func s3Field(_ title: String, id: String, text: Binding<String>, prompt: String? = nil,
                         secure: Bool = false) -> some View {
        LabeledContent(title) {
            SettingsTextField(text: text, title: title, id: "s3.\(id)", prompt: prompt, secure: secure) { field in
                if secure { model.secretField = field }
            }
                .frame(minWidth: 140, idealWidth: 300, maxWidth: 300)
        }
    }

    private var control: some View {
        Group {
            Section("API для программ") {
                toggle("API для программ (только этот Mac)", .api,
                       detail: "Программы на этом Mac могут управлять записью и читать расшифровки. Доступ защищён токеном.")
                button("Скопировать токен", "copyToken", .copyToken)
                    .disabled(state.toggles[.api] != true)
                notice(state.apiNotice)
            }
            Section("Ссылки и виджеты") {
                toggle("Разрешить управление ссылками callrecorder://", .urlCommands,
                       detail: "Виджеты могут запускать и останавливать запись.")
                toggle("Публиковать статус для виджетов", .publicStatus)
            }
        }
    }

    private var permissions: some View {
        Group {
            Section {
                permission(.microphone, "Микрофон", detail: "Ваш голос (дорожка mic).")
                permission(.systemAudio, "Запись системного звука", detail: "Голоса собеседников (дорожка system).")
                permission(.accessibility, "Универсальный доступ", detail: "Заголовки окон для названий записей. Необязательно.")
            }
            Section {
                button("Обновить статус", "refreshPermissions", .refreshPermissions)
            }
        }
    }

    private var updates: some View {
        let update = state.update
        return Group {
            Section("Версия приложения") {
                if !update.version.isEmpty { LabeledContent("Установлена", value: update.version) }
                if let version = update.newVersion { LabeledContent("Доступна", value: version) }
                if update.enabled {
                    toggle("Проверять автоматически", .updateAuto)
                    LabeledContent("Последняя проверка", value: update.lastCheck.map(Self.dateFormatter.string) ?? "ещё не было")
                }
                if !update.text.isEmpty { Text(update.text) }
                if let error = update.error { notice(SettingsNotice(error, isError: true)) }
            }
            if !update.notes.isEmpty {
                Section("Что нового") {
                    Text(update.notes).textSelection(.enabled)
                }
            }
            if update.enabled {
                Section {
                    if let warning = update.warning { hint(warning) }
                    HStack(spacing: 8) {
                        button("Проверить обновления", "checkUpdates", .checkUpdates)
                            .disabled(update.busy)
                        if update.canInstall, let version = update.newVersion {
                            button("Обновить до \(version)", "installUpdate", .installUpdate)
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        return formatter
    }()

    private func access(_ permission: SettingsPermission) -> SettingsAccess {
        state.permissions[permission] ?? .unknown
    }

    private func permission(_ permission: SettingsPermission, _ title: String, detail: String) -> some View {
        let status = access(permission)
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent {
                Text(status.title)
            } label: {
                row(title, detail)
            }
            if status == .denied { hint("Включите вручную в Системных настройках.") }
            if status == .unknown { hint("Статус проверится при первой записи.") }
            HStack(spacing: 8) {
                if status.canRequest {
                    button("Запросить", "request.\(permission.rawValue)", .requestPermission(permission))
                }
                button("Открыть настройки", "open.\(permission.rawValue)", .openPermission(permission))
            }
        }
    }

    private func delay(_ title: String, id: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Slider(value: value, in: range, step: step) { Text(title) }
                    .labelsHidden()
                    .frame(maxWidth: 160)
                    .accessibilityIdentifier(id)
                Text("\(Int(value.wrappedValue)) с")
                    .monospacedDigit()
            }
        } label: {
            Text(title)
        }
    }

    private func binding<Value>(_ read: @escaping () -> Value, _ command: @escaping (Value) -> SettingsCommand) -> Binding<Value> {
        Binding(get: read, set: { model.send(command($0)) })
    }

    private func toggle(_ title: String, _ option: SettingsToggle, detail: String? = nil) -> some View {
        Toggle(isOn: binding({ state.toggles[option] ?? false }) { .toggle(option, $0) }) {
            if let detail { row(title, detail) } else { Text(title) }
        }
        .accessibilityIdentifier("toggle.\(option.rawValue)")
    }

    private func button(_ title: String, _ id: String, _ command: SettingsCommand) -> some View {
        Button(title) { model.send(command) }.accessibilityIdentifier(id)
    }

    private func row(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            hint(detail)
        }
    }

    private func hint(_ detail: String) -> some View {
        Text(detail).font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private func notice(_ value: SettingsNotice?) -> some View {
        if let value {
            Text(value.text)
                .font(.callout)
                .foregroundStyle(value.isError ? Color.primary : Color.secondary)
                .textSelection(.enabled)
        }
    }

    private func saveS3(test: Bool) {
        model.send(.saveS3(model.s3, secret: model.secret, test: test))
    }
}

/// Редакторы S3 принимают команды меню «Правка» и обновляют форму при каждом вводе.
private struct SettingsTextField: NSViewRepresentable {
    @Binding var text: String
    let title: String
    let id: String
    let prompt: String?
    let secure: Bool
    var bindField: (NSTextField) -> Void = { _ in }

    func makeNSView(context: Context) -> NSTextField {
        let field = secure ? NSSecureTextField(string: text) : NSTextField(string: text)
        field.delegate = context.coordinator
        field.setAccessibilityLabel(title)
        field.setAccessibilityIdentifier(id)
        bindField(field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = prompt
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) { commit(notification) }
        func controlTextDidEndEditing(_ notification: Notification) { commit(notification) }

        private func commit(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let value = field.currentEditor()?.string ?? field.stringValue
            if text.wrappedValue != value { text.wrappedValue = value }
        }
    }
}
