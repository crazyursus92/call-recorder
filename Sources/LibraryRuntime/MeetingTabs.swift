import AnalysisKit
import LibraryKit
import LLMKit
import SwiftUI

/// Вкладки страницы встречи: итог по разделам и отдельно полный диалог.
enum MeetingTab: String, CaseIterable, Identifiable {
    case summary, tasks, decisions, dialog
    var id: String { rawValue }

    var title: String {
        switch self {
        case .summary: return "Резюме"
        case .tasks: return "Задачи"
        case .decisions: return "Договорённости"
        case .dialog: return "Диалог"
        }
    }

    var part: MeetingDigest.Part? {
        switch self {
        case .summary: return .summary
        case .tasks: return .tasks
        case .decisions: return .decisions
        case .dialog: return nil
        }
    }

    /// Какой шаблон разбора заполняет вкладку.
    var templateID: String { self == .summary ? PromptTemplate.summary.id : PromptTemplate.decisions.id }

    /// Открывается сразу: «Резюме», если оно есть, иначе диалог.
    static func initial(for digest: MeetingDigest) -> MeetingTab { digest.summary != nil ? .summary : .dialog }
}

/// Сохранённые разборы встречи, перечитываются после нового разбора и смены расшифровки.
@MainActor
final class DigestLoader: ObservableObject {
    @Published private(set) var digest = MeetingDigest()
    @Published private(set) var loadedFor: String?

    func load(_ meeting: MeetingSummary) async {
        let directory = meeting.directory
        let digest = await Task.detached(priority: .userInitiated) {
            MeetingDigest.make(records: AnalysisStore.load(directory), fingerprint: AnalysisStore.transcriptFingerprint(directory))
        }.value
        self.digest = digest
        loadedFor = meeting.id
    }

    static func key(_ meeting: MeetingSummary, analysing: Bool) -> String {
        let analysis = TranscriptTextIndex.stamp(meeting.directory.appendingPathComponent(AnalysisStore.fileName)) ?? "-"
        let transcript = TranscriptTextIndex.stamp(meeting.directory.appendingPathComponent("transcript.json")) ?? "-"
        return [meeting.id, analysis, transcript, analysing ? "1" : "0"].joined(separator: "|")
    }
}

struct DigestTabView: View {
    let tab: MeetingTab
    let entry: MeetingDigest.Entry?
    let canAnalyse: Bool
    let analyse: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let entry {
                    if entry.isStale {
                        Label("Расшифровка изменилась после этого разбора: результат мог устареть.",
                              systemImage: "clock.badge.exclamationmark")
                            .font(.callout).foregroundStyle(.orange)
                    }
                    Text(AnalysisMarkdown.render(entry.text))
                        .font(.body).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(source(entry)).font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(emptyText).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Разобрать", action: analyse).disabled(!canAnalyse)
                            .help(canAnalyse ? "Разобрать расшифровку" : "Разбор доступен, когда есть расшифровка с речью")
                    }
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
    }

    private var emptyText: String {
        switch tab {
        case .summary: return "Резюме пока нет. Нажмите «Разобрать», чтобы его составить."
        case .tasks: return "Задач пока нет. Нажмите «Разобрать», чтобы выписать задачи и договорённости."
        default: return "Договорённостей пока нет. Нажмите «Разобрать», чтобы выписать договорённости и задачи."
        }
    }

    private func source(_ entry: MeetingDigest.Entry) -> String {
        let service = AnalysisService(rawValue: entry.service)?.title ?? entry.service
        return "Разбор: " + [service, entry.model, DateText.short(entry.createdAt)].compactMap { $0 }.joined(separator: " · ")
    }
}
