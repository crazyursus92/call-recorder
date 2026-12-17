import AnalysisKit
import AppKit
import LibraryKit
import LLMKit
import SwiftUI

struct AnalysisButton: View {
    @ObservedObject var model: MeetingModel

    var body: some View {
        Button { AnalysisCenter.shared.open(model.id) } label: {
            Label("Разобрать", systemImage: "sparkles").labelStyle(.titleAndIcon)
        }
        .disabled(!hasSpeech)
        .help(hasSpeech ? "Разобрать расшифровку" : "Разбор доступен, когда есть расшифровка с речью")
    }

    private var hasSpeech: Bool {
        if case .loaded(let p) = model.content { return p.lines.contains { !$0.text.isEmpty } }
        return false
    }
}

extension View {
    func analysisSheet(model: MeetingModel) -> some View { modifier(AnalysisSheetPresenter(model: model)) }
}

private struct AnalysisSheetPresenter: ViewModifier {
    let model: MeetingModel
    @ObservedObject private var center = AnalysisCenter.shared

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { center.sheetMeetingID == model.id },
                                        set: { if !$0 { center.sheetMeetingID = nil } })) {
                AnalysisSheet(model: model, center: center)
            }
            .onDisappear { if center.sheetMeetingID == model.id { center.sheetMeetingID = nil } }
    }
}

struct AnalysisSheet: View {
    @ObservedObject var model: MeetingModel
    @ObservedObject var center: AnalysisCenter
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var record: AnalysisRecord? {
        guard center.stored?.meetingID == model.id else { return nil }
        return center.stored?.records.first { $0.template == center.templateID }
    }

    private var failure: String? {
        guard let f = center.failure, f.meetingID == model.id, f.templateID == center.templateID else { return nil }
        return f.text
    }

    private var installed: Bool? { center.installed[center.service] }
    private var runningHere: Bool { center.running?.meetingID == model.id && center.running?.templateID == center.templateID }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Разбор встречи").font(.title2.weight(.bold))
                    Text(model.summary.title).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Menu {
                    Picker("Сервис", selection: $center.service) {
                        ForEach(AnalysisService.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    if let record {
                        Button { copy(record) } label: { Label("Скопировать результат", systemImage: "doc.on.doc") }
                    }
                } label: { Image(systemName: "ellipsis.circle").font(.title2).accessibilityLabel("Ещё") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Сервис и копирование")
            }
            Picker("Шаблон", selection: $center.templateID) {
                ForEach(PromptTemplate.builtin, id: \.id) { Text($0.shortName).tag($0.id) }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.large).fixedSize()
            if installed == false { message(center.service.missingCLI) }
            status
            resultArea
            footer
        }
        .padding(20)
        .frame(width: 600, height: 520)
        .onExitCommand { dismiss() }
        .background(AllowTermination())
        .task(id: center.service) { await center.checkInstalled(center.service) }
        .task(id: TranscriptTextIndex.stamp(model.summary.directory.appendingPathComponent("transcript.json"))) {
            await center.reload(model.summary)
        }
        .onChange(of: center.templateID) { copied = false }
        .onChange(of: record) { copied = false }
    }

    private func copy(_ record: AnalysisRecord) {
        SystemActions.current.copy(record.text)
        copied = true
    }

    @ViewBuilder private var status: some View {
        if let running = center.running {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                TimelineView(.periodic(from: running.startedAt, by: 1)) { context in
                    Text(runningText(running) + " " + Formatting.clock(context.date.timeIntervalSince(running.startedAt)))
                        .font(.callout).monospacedDigit().lineLimit(2)
                }
                Spacer(minLength: 8)
                Button("Отменить") { center.cancel() }
            }
            .cardStyle()
        } else if let failure {
            message(failure)
        }
    }

    private func runningText(_ running: AnalysisCenter.Running) -> String {
        if running.meetingID != model.id { return "\(running.service.title) разбирает другую встречу: «\(running.meetingTitle)»." }
        if running.templateID == center.templateID { return "\(running.service.title) разбирает встречу…" }
        let name = PromptTemplate.builtin.first { $0.id == running.templateID }?.shortName ?? running.templateID
        return "\(running.service.title) разбирает по шаблону «\(name)»."
    }

    private func message(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .cardStyle()
    }

    @ViewBuilder private var resultArea: some View {
        if let record {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(byline(record)).font(.caption).foregroundStyle(.secondary)
                    if copied { Label("Скопировано", systemImage: "checkmark").font(.caption).foregroundStyle(Color.accentColor) }
                }
                if let now = center.stored?.fingerprint, now != record.transcriptSHA256 {
                    Label("Расшифровка изменилась после этого разбора: результат мог устареть.", systemImage: "clock.badge.exclamationmark")
                        .font(.caption).foregroundStyle(.orange)
                }
                ScrollView {
                    Text(AnalysisMarkdown.render(record.text)).lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .cardStyle()
        } else {
            Text(runningHere ? "Результат появится здесь. Лист можно закрыть: разбор продолжится." : "По этому шаблону разбора ещё нет.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func byline(_ record: AnalysisRecord) -> String {
        let service = AnalysisService(rawValue: record.service)?.title ?? record.service
        return [service, record.model, DateText.short(record.createdAt)].compactMap { $0 }.joined(separator: " · ")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(center.service.destination + " Аудио не отправляется.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if installed == nil { Text("Проверяем программу…").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
            Button(record == nil ? "Разобрать" : "Разобрать заново") { center.start(model.summary) }
                .prominent()
                .disabled(installed != true || center.running != nil)
        }
        .controlSize(.large)
    }
}

/// Открытый лист по умолчанию не даёт завершить приложение: ни ⌘Q, ни выход основного процесса не сработали бы.
struct AllowTermination: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.preventsApplicationTerminationWhenModal = false
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
