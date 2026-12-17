import LibraryKit
import SwiftUI

struct TranscriptArea: View {
    @ObservedObject var model: MeetingModel
    @ObservedObject var cursor: TranscriptCursor
    let processing: Bool   // ход обработки публикует `JobController`, этот вид за ним не следит

    var body: some View {
        switch model.content {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .none:
            EmptyHint(symbol: "text.alignleft", title: noneTitle, text: noneText)
        case .unavailable(let message):
            EmptyHint(symbol: "exclamationmark.triangle", title: "Расшифровку нельзя открыть", text: message)
        case .loaded(let p):
            if p.lines.isEmpty {
                EmptyHint(symbol: "speaker.slash", title: "Речь не распознана", text: "В записи не нашлось слов.")
            } else {
                TranscriptList(model: model, cursor: cursor, lines: p.lines)
            }
        }
    }

    private var noneTitle: String { model.summary.status == .notFinalized ? "Запись не завершена" : "Расшифровки пока нет" }
    private var noneText: String {
        // Идущая обработка видна раньше, чем статус на диске: не советуем нажимать «Расшифровать».
        if processing { return "Расшифровка появится, когда обработка закончится." }
        switch model.summary.status {
        case .notProcessed: return "Нажмите «Расшифровать» в панели сверху."
        case .waitingModel: return "Скачайте модель, и обработка продолжится."
        case .running, .queued: return "Расшифровка появится, когда обработка закончится."
        default: return "Когда обработка завершится, текст появится здесь."
        }
    }
}

struct TranscriptList: View {
    @ObservedObject var model: MeetingModel
    @ObservedObject var cursor: TranscriptCursor
    let lines: [DisplayLine]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { i, line in
                        LineRow(line: line, isCurrent: cursor.index == i,
                                   startsTurn: i == 0 || lines[i - 1].speakerKey != line.speakerKey)
                            .id(line.id)
                            .onTapGesture { model.seek(to: line.start) }
                            .accessibilityAction { model.seek(to: line.start) }
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
                .frame(maxWidth: 800, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .accessibilityLabel("Расшифровка")
            .background(ScrollWatcher { if cursor.follow { cursor.follow = false } })
            .onChange(of: cursor.scrollTick) { _, _ in
                guard cursor.follow, let i = cursor.scrollTarget ?? cursor.index, lines.indices.contains(i) else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { proxy.scrollTo(lines[i].id, anchor: .center) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !cursor.follow, model.playback.isPlaying || cursor.index != nil {
                    Button { model.followCurrent() } label: { Label("К текущей реплике", systemImage: "arrow.down.to.line") }
                        .prominent().padding(16)
                }
            }
        }
    }
}

struct LineRow: View, Equatable {
    let line: DisplayLine
    let isCurrent: Bool
    /// Первая реплика говорящего подряд: с кружком и именем.
    let startsTurn: Bool
    @Environment(\.whoIs) private var whoIs

    static func == (l: Self, r: Self) -> Bool { l.line == r.line && l.isCurrent == r.isCurrent && l.startsTurn == r.startsTurn }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if startsTurn { Avatar(name: line.name, color: Palette.color(line.colorIndex)) }
                else { Color.clear.frame(width: 32, height: 1) }
            }
            .onTapGesture { assign() }
            VStack(alignment: .leading, spacing: 4) {
                if startsTurn {
                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            Text(line.name).italic(line.isGuess).font(.body.weight(.semibold))
                            if line.isGuess { Image(systemName: "questionmark.circle").imageScale(.small).foregroundStyle(.secondary) }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { assign() }
                        .help(line.assignableSpeakerID != nil ? "Кто это? Нажмите, чтобы назвать говорящего.\n" + (line.hint ?? "") : (line.hint ?? line.name))
                        Text(Formatting.clock(line.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Text(line.text).font(.body).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12).padding(.top, startsTurn ? 12 : 4).padding(.bottom, 4)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(isCurrent ? Color.accentColor.opacity(0.14) : .clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(line.name)\(line.isGuess ? " (предположение)" : ""), \(Formatting.clock(line.start)): \(line.text)")
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint("Перемотать к этой реплике")
        .accessibilityAction(named: "Кто это?") { assign() }
    }

    private func assign() { if let id = line.assignableSpeakerID { whoIs?.open(id) } }
}
