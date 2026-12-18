import AnalysisKit
import AppKit
import LibraryKit
import SwiftUI

/// Встреча: заголовок, расшифровка с воздухом и одна плавающая панель плеера внизу.
struct MeetingDetailView: View {
    @ObservedObject var model: MeetingModel
    @ObservedObject var library: LibraryModel
    @ObservedObject private var jobs: JobController
    @ObservedObject private var analysis = AnalysisCenter.shared
    @StateObject private var digest = DigestLoader()
    /// Выбранная вкладка; nil — по умолчанию для этой встречи.
    @State private var chosenTab: MeetingTab?
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool

    init(model: MeetingModel, library: LibraryModel) {
        self.model = model
        self.library = library
        _jobs = ObservedObject(wrappedValue: library.jobs)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let banner = bannerText { StatusBanner(model: model, text: banner, jobs: jobs) }
            if let n = model.notice { NoticeBar(notice: n) { model.dismissNotice() } }
            tabPicker
            Divider()
            Group {
                if let part = tab.part {
                    DigestTabView(tab: tab, entry: currentDigest[part], canAnalyse: hasSpeech) {
                        analysis.templateID = tab.templateID
                        analysis.open(model.id)
                    }
                } else {
                    TranscriptArea(model: model, cursor: model.cursor, processing: model.job != nil)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { PlayerPanel(model: model, playback: model.playback) }
        }
        .frame(minWidth: 480, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .toolbar { toolbar }
        .analysisSheet(model: model)
        .task(id: DigestLoader.key(model.summary, analysing: analysis.running?.meetingID == model.id)) {
            await digest.load(model.summary)
        }
        .onChange(of: model.id) { _, _ in chosenTab = nil; editingTitle = false }
        .environment(\.whoIs, WhoIsAction { [weak model, weak library] speakerID in
            guard let model, let library, case .loaded(let p) = model.content,
                  let info = p.speakers.first(where: { $0.id == speakerID }), info.isAssignable else { return }
            library.modal = .whoIs(WhoIsModel(speaker: info, meeting: model, library: library))
        })
    }

    /// Название: двойной щелчок или карандаш — правка, Return или уход фокуса — сохранить, Esc — отменить.
    /// Пустое название возвращает прежнее (из окна созвона или заметки).
    @ViewBuilder private var titleRow: some View {
        if editingTitle {
            TextField("Название встречи", text: $titleDraft)
                .textFieldStyle(.plain)
                .font(.title.weight(.bold))
                .focused($titleFocused)
                .onSubmit { finishRename(save: true) }
                .onExitCommand { finishRename(save: false) }
                .onChange(of: titleFocused) { _, focused in if !focused { finishRename(save: true) } }
                .accessibilityLabel("Название встречи")
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(model.summary.title).font(.title.weight(.bold)).lineLimit(2)
                    .onTapGesture(count: 2) { startRename() }
                Button { startRename() } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Переименовать встречу")
                    .accessibilityLabel("Переименовать встречу")
            }
        }
    }

    private func startRename() {
        titleDraft = model.summary.title
        editingTitle = true
        DispatchQueue.main.async { titleFocused = true }
    }

    private func finishRename(save: Bool) {
        guard editingTitle else { return }
        editingTitle = false
        if save { model.rename(titleDraft) }
    }

    /// Пока разбор этой встречи не прочитан, вкладки итога пустые: не показываем чужой итог.
    private var currentDigest: MeetingDigest { digest.loadedFor == model.id ? digest.digest : MeetingDigest() }

    private var tab: MeetingTab { chosenTab ?? MeetingTab.initial(for: currentDigest) }

    private var tabPicker: some View {
        Picker("Раздел", selection: Binding(get: { tab }, set: { chosenTab = $0 })) {
            ForEach(MeetingTab.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24).padding(.bottom, 10)
    }

    private var hasSpeech: Bool {
        if case .loaded(let p) = model.content { return p.lines.contains { !$0.text.isEmpty } }
        return false
    }

    private var bannerText: String? {
        if let job = model.job { return job.title + (job.fraction.map { ", \(Int($0 * 100)) %" } ?? "…") }
        return model.summary.status.banner(hasTranscript: model.summary.hasTranscript)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            titleRow
            Text([DateText.long(model.summary.startedAt), Formatting.duration(model.summary.durationSec), model.summary.appName]
                    .joined(separator: " · "))
                .font(.callout).foregroundStyle(.secondary)
            let parts = library.parts(of: model.summary.id)
            if parts.count > 1 {
                HStack(spacing: 8) {
                    Label("Части встречи", systemImage: "link").foregroundStyle(.secondary)
                    ForEach(Array(parts.enumerated()), id: \.element.id) { i, part in
                        Button("\(i + 1)") { library.selection = part.id }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(part.id == model.summary.id)
                            .help("\(part.title), \(DateText.short(part.startedAt))")
                            .accessibilityLabel("Часть \(i + 1) из \(parts.count)")
                    }
                }.font(.callout)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 12)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            processMenu
            AnalysisButton(model: model)
            Menu {
                Button { model.copyTranscript() } label: { Label("Скопировать расшифровку", systemImage: "doc.on.doc") }
                    .disabled(!hasTranscript)
                Button { model.exportMarkdown() } label: { Label("Экспорт в Markdown…", systemImage: "square.and.arrow.up") }
                    .disabled(!hasTranscript)
                Button { startRename() } label: { Label("Переименовать…", systemImage: "pencil") }
                if model.screenVideo != nil {
                    Button { model.openScreenVideo() } label: { Label("Открыть запись экрана", systemImage: "display") }
                }
                Divider()
                Button { model.revealInFinder() } label: { Label("Показать в Finder", systemImage: "folder") }
            } label: { Label("Ещё", systemImage: "ellipsis") }
            .menuIndicator(.hidden)
            .help("Копирование, экспорт, Finder")
        }
    }

    private var hasTranscript: Bool { if case .loaded = model.content { return true }; return false }

    @ViewBuilder private var processMenu: some View {
        let status = model.summary.status
        if model.job != nil || (status.isRunning && !model.otherJobRunning) {
            Button(role: .destructive) { model.cancelProcessing() } label: { Label("Отменить обработку", systemImage: "xmark.circle") }
                .help("Отменить обработку")
        } else if case .waitingModel = status {
            Button { model.downloadModels() } label: { Label("Скачать модель", systemImage: "arrow.down.circle") }
                .disabled(jobs.isBusy)
        } else if status == .notProcessed || status == .queued {
            Button { model.process(nil) } label: { Label("Расшифровать", systemImage: "text.badge.plus") }
                .disabled(!model.canProcess).help("Расшифровать")
        } else if status.canReprocess {
            Menu {
                if status != .ready, status != .noSpeech {
                    Button("Повторить с места остановки") { model.process(nil) }
                    Divider()
                }
                Button("Весь процесс заново") { model.process(.all) }
                Button("С определения имён") { model.process(.fromNames) }
            } label: { Label("Переобработать", systemImage: "arrow.clockwise") }
                .disabled(!model.canProcess).help("Переобработать")
        }
    }
}

extension ProcessingStatus {
    var canReprocess: Bool {
        switch self {
        case .ready, .noSpeech, .failed, .cancelled, .interrupted: return true
        default: return false
        }
    }
}

struct StatusBanner: View {
    @ObservedObject var model: MeetingModel
    let text: String
    @ObservedObject var jobs: JobController

    var body: some View {
        let status = model.summary.status
        let job = model.job
        HStack(spacing: 12) {
            Image(systemName: job != nil ? "waveform" : status.symbol).font(.title2).foregroundStyle(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                if job != nil || status.isRunning {
                    if let f = job?.fraction { ProgressView(value: f).frame(maxWidth: 280) }
                    else { ProgressView().progressViewStyle(.linear).frame(maxWidth: 280) }
                }
            }
            Spacer(minLength: 8)
            actions
        }
        .cardStyle()
        .padding(.horizontal, 24).padding(.bottom, 12)
        .accessibilityElement(children: .contain)
    }

    /// Красный оставлен для записи и удаления: ошибка обработки оранжевая.
    private var tint: Color {
        switch model.job != nil ? StatusTone.progress : model.summary.status.tone {
        case .error, .warning: return .orange
        case .progress: return .accentColor
        default: return .secondary
        }
    }

    @ViewBuilder private var actions: some View {
        let status = model.summary.status
        if model.job != nil || status.isRunning {
            Button("Отменить") { model.cancelProcessing() }
        } else if case .waitingModel(let models) = status {
            Button("Скачать модель (\(models.map(\.sizeText).joined(separator: " + ")))") { model.downloadModels() }
                .prominent().disabled(jobs.isBusy)
        } else if status == .cancelled || status == .interrupted || status == .queued {
            Button("Продолжить") { model.process(nil) }.prominent().disabled(!model.canProcess)
        } else if case .failed = status {
            Button("Повторить") { model.process(nil) }.prominent().disabled(!model.canProcess)
        }
    }
}

struct NoticeBar: View {
    let notice: JobController.Notice
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(notice.isError ? Color.orange : .secondary)
            Text(notice.text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                .accessibilityLabel("Скрыть сообщение")
        }
        .padding(.horizontal, 24).padding(.bottom, 8)
    }
}
