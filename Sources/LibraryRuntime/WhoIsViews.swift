import LibraryKit
import SwiftUI

/// Действие «Кто это?» для строки расшифровки и легенды; передаётся через окружение, чтобы строки оставались Equatable.
struct WhoIsAction {
    var open: (String) -> Void
}
private struct WhoIsKey: EnvironmentKey { static let defaultValue: WhoIsAction? = nil }
extension EnvironmentValues {
    var whoIs: WhoIsAction? {
        get { self[WhoIsKey.self] }
        set { self[WhoIsKey.self] = newValue }
    }
}

/// Слой модальных карточек поверх окна. Рисуется внутри окна: так он виден и на снимке собственного окна.
struct ModalHost: View {
    @ObservedObject var library: LibraryModel

    var body: some View {
        if let modal = library.modal {
            ZStack {
                Color.black.opacity(0.25).ignoresSafeArea()
                    .accessibilityHidden(true)
                Group {
                    switch modal {
                    case .whoIs(let m): WhoIsCard(model: m, library: library)
                    case .deletePerson(let p): DeleteCard(person: p, library: library)
                    case .mergePeople(let s, let t): MergeCard(source: s, target: t, library: library)
                    case .refresh(let r): RefreshCard(model: r, library: library)
                    }
                }
                .padding(24)
                .frame(width: 440)
                .glassPanel(radius: 24)
                .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
                .controlSize(.large)
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isModal)
            }
            .id(modal.id)
            .transition(.opacity)
        }
    }
}

struct WhoIsCard: View {
    @ObservedObject var model: WhoIsModel
    @ObservedObject var library: LibraryModel
    @ObservedObject private var fragments: FragmentState
    @ObservedObject private var people: PeopleModel
    @FocusState private var focused: Bool

    init(model: WhoIsModel, library: LibraryModel) {
        self.model = model
        self.library = library
        _people = ObservedObject(wrappedValue: library.people)
        _fragments = ObservedObject(wrappedValue: library.fragmentState)
    }

    private var playing: Bool { fragments.currentKey == model.fragmentKey }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            switch model.stage {
            case .saved(let saved): SavedView(model: model, saved: saved, library: library)
            default: chooser
            }
        }
        .onAppear { model.onAppear(); model.inspect(); focused = true }
        .onDisappear { model.stopFragment() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Avatar(name: model.speaker.displayName, color: Palette.color(model.speaker.colorIndex), size: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text("Кто это?").font(.title2.weight(.bold))
                HStack(spacing: 3) {
                    Text(model.speaker.displayName).italic(model.speaker.isGuess)
                    if model.speaker.isGuess { Image(systemName: "questionmark.circle").imageScale(.small) }
                }.font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if let f = model.fragment {
                Button { model.togglePlay() } label: {
                    Label(playing ? "Стоп" : "Послушать", systemImage: playing ? "stop.fill" : "play.fill")
                }
                .help("Прослушать характерный фрагмент: \(Formatting.clock(f.start))–\(Formatting.clock(f.end))")
                .accessibilityLabel(playing ? "Остановить фрагмент" : "Послушать фрагмент речи этого говорящего")
            }
        }
    }

    @ViewBuilder private var chooser: some View {
        if model.speaker.isGuess, let name = model.speaker.rawName, model.duplicates.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.speaker.hint ?? "Имя определено автоматически — это предположение.").font(.caption).foregroundStyle(.secondary)
                Button { model.confirmGuess() } label: { Label("Да, это \(name)", systemImage: "checkmark.circle.fill") }
                    .prominent().disabled(model.isWorking)
            }
            .cardStyle()
        }
        if let note = oldRecordingNote {
            Label(note, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !model.duplicates.isEmpty { duplicatePanel } else { picker }
        if let e = model.error {
            Label(e, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            if model.hasName {
                Button(role: .destructive) { model.clearName() } label: { Label("Снять имя", systemImage: "person.crop.circle.badge.minus") }
                    .disabled(model.isWorking)
                    .help("Убрать имя у этого говорящего: автоматические имена больше не подставятся")
            }
            Spacer()
            if model.isWorking { ProgressView().controlSize(.small) }
            Button("Отмена") { library.modal = nil }.keyboardShortcut(.cancelAction)
        }
    }

    private var oldRecordingNote: String? {
        model.embeddingStatus == .needsDiarization
            ? "Эта запись обработана старой версией: имя сохранится, а голос запомнится после повторного разделения собеседников."
            : nil
    }

    private var picker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Найти человека или ввести новое имя", text: $model.query)
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit { model.createNew() }
                    .accessibilityLabel("Имя человека")
                    .disabled(model.isWorking)
                    .onAppear { DispatchQueue.main.async { focused = true } }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.06)))
            let matches = model.matches
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(matches.prefix(40)) { p in
                        Button { model.choose(p) } label: {
                            HStack(spacing: 8) {
                                Avatar(name: p.name, color: Avatar.neutral, size: 24)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(p.name)
                                    if !p.aliases.isEmpty { Text(p.aliases.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                Text(PeopleText.meetings(p.recordingCount)).font(.caption).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle()).padding(.vertical, 4).padding(.horizontal, 8)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(p.name), \(PeopleText.meetings(p.recordingCount))")
                        .accessibilityHint("Назначить этого человека")
                    }
                    if matches.isEmpty, model.typedName.isEmpty, people.load == .loaded {
                        Text("В банке пока никого нет: введите имя, чтобы создать первого человека.")
                            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                }
            }
            .frame(maxHeight: 170)
            if !model.typedName.isEmpty {
                Button { model.createNew() } label: { Label("Новый человек «\(model.typedName)»", systemImage: "plus.circle") }
                    .disabled(model.isWorking)
            }
        }
    }

    private var duplicatePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Такой человек уже есть", systemImage: "person.2.fill").font(.headline)
            Text("Чтобы не плодить дубликаты, выберите существующего. Его голос станет точнее.").font(.caption).foregroundStyle(.secondary)
            ForEach(model.duplicates) { c in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.name)
                        if !c.aliases.isEmpty { Text(c.aliases.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Button("Это он") { model.useExisting(c) }.prominent()
                        .accessibilityLabel("Это \(c.name)")
                }
            }
            HStack {
                Button("Всё равно создать нового") { model.createAnyway() }
                Button("Назад") { model.dismissDuplicates() }
            }
        }
        .cardStyle()
    }
}

private struct SavedView: View {
    @ObservedObject var model: WhoIsModel
    let saved: WhoIsModel.Saved
    @ObservedObject var library: LibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(saved.cleared ? "Имя снято" : "Готово: \(saved.name ?? "")", systemImage: "checkmark.circle.fill")
                .font(.headline).foregroundStyle(.green)
            ForEach(Array(notes.enumerated()), id: \.offset) { _, n in
                Label(n.text, systemImage: n.symbol).font(.callout).foregroundStyle(n.warning ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if saved.outcome.embeddingStatus == .needsDiarization {
                Button("Разделить собеседников заново") { model.reprocessDiarization() }
                    .help("Запустит обработку с этапа разделения собеседников")
            }
            if (saved.outcome.sampleSaved || saved.cleared), saved.othersToRefresh > 0 {
                Divider()
                Text("Пересчитать имена в других обработанных встречах (\(saved.othersToRefresh))? Это не делается без вашего согласия.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Пересчитать") { model.offerRefresh() }.prominent()
                    Button("Не сейчас") { library.modal = nil }
                }
            } else {
                HStack { Spacer(); Button("Готово") { library.modal = nil }.keyboardShortcut(.defaultAction) }
            }
        }
    }

    private var notes: [(text: String, symbol: String, warning: Bool)] {
        var out: [(String, String, Bool)] = []
        let name = saved.name ?? "Этот человек"
        switch saved.outcome.embeddingStatus {
        case .needsDiarization?:
            out.append(("Имя сохранено. Запись обработана старой версией, поэтому голос запомнится только после повторного разделения собеседников.", "info.circle", false))
        case .insufficientSpeech?:
            out.append(("Имя сохранено, но чистой речи этого говорящего мало (без перебиваний и шума), поэтому голос не запомнен.", "info.circle", false))
        case .ready? where saved.outcome.sampleSaved:
            out.append(("Голос запомнен: в новых встречах \(name) будет определяться автоматически.", "waveform", false))
        default:
            if !saved.cleared { out.append(("Имя сохранено во встрече.", "info.circle", false)) }
        }
        if let e = saved.outcome.refreshError {
            out.append(("Назначение сохранено, но расшифровка пока не обновилась: \(e). Предыдущий текст доступен.", "exclamationmark.triangle.fill", true))
        }
        return out
    }
}

// MARK: Подтверждения

struct DeleteCard: View {
    let person: Person
    @ObservedObject var library: LibraryModel
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Удалить «\(person.name)»?", systemImage: "trash").font(.title2.weight(.bold))
            Text("Будут стёрты все образцы голоса и псевдонимы этого человека, а его ручные назначения во встречах — сняты. Имя в уже готовых расшифровках останется, пока вы не пересчитаете встречи. Отменить удаление нельзя.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout) }
            HStack {
                Spacer()
                if library.people.busy { ProgressView().controlSize(.small) }
                Button("Отмена") { library.modal = nil }.keyboardShortcut(.cancelAction)
                Button("Удалить", role: .destructive) { delete() }.disabled(library.people.busy)
            }
        }
    }

    private func delete() {
        let id = person.id
        Task {
            let r = await library.people.perform { await $0.delete(person: id) }
            switch r {
            case .success: library.modal = nil; library.offerRefresh()
            case .failure(let f): error = f.userText
            }
        }
    }
}

struct MergeCard: View {
    let source: Person
    let target: Person
    @ObservedObject var library: LibraryModel
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Объединить людей?", systemImage: "arrow.triangle.merge").font(.title2.weight(.bold))
            Text("«\(source.name)» будет объединён с «\(target.name)»: образцы голоса и псевдонимы перейдут к «\(target.name)», а «\(source.name)» исчезнет из банка. Отменить объединение нельзя.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout) }
            HStack {
                Spacer()
                if library.people.busy { ProgressView().controlSize(.small) }
                Button("Отмена") { library.modal = nil }.keyboardShortcut(.cancelAction)
                Button("Объединить") { merge() }.prominent().disabled(library.people.busy)
            }
        }
    }

    private func merge() {
        let s = source.id, t = target.id
        Task {
            let r = await library.people.perform { await $0.merge(source: s, target: t) }
            switch r {
            case .success: library.people.selected = t; library.modal = nil; library.offerRefresh()
            case .failure(let f): error = f.userText
            }
        }
    }
}

struct RefreshCard: View {
    @ObservedObject var model: RefreshModel
    @ObservedObject var library: LibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Обновить другие встречи", systemImage: "arrow.triangle.2.circlepath").font(.title2.weight(.bold))
            switch model.phase {
            case .offer:
                Text("Пересчитать имена в других обработанных встречах (\(model.meetings.count))? Тексты не меняются, пересчитываются только имена говорящих. Занятые обработкой записи будут пропущены.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Не сейчас") { library.modal = nil }.keyboardShortcut(.cancelAction)
                    Button("Пересчитать") { model.start() }.prominent()
                }
            case .running:
                ProgressView(value: model.tally.fraction)
                Text("Обновлено \(model.tally.processed) из \(model.tally.total)").font(.callout).monospacedDigit()
                busyList
                HStack { Spacer(); Button("Остановить") { model.cancel() }.help("Остановится после текущей пачки") }
            case .done:
                Label("Обновлено: \(model.tally.refreshed) из \(model.tally.total)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(model.tally.refreshed == model.tally.total ? .green : .orange)
                if model.wasCancelled, !model.tally.isComplete {
                    Text("Остановлено: остальные встречи можно пересчитать позже.").font(.callout).foregroundStyle(.secondary)
                }
                busyList
                if !model.tally.failed.isEmpty {
                    Text("Не удалось обновить: \(model.tally.failed.keys.sorted().prefix(5).map(model.title(for:)).joined(separator: ", "))\(model.tally.failed.count > 5 ? " и ещё \(model.tally.failed.count - 5)" : "").")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if let f = model.tally.batchFailure { Text(f).font(.callout).foregroundStyle(.orange) }
                HStack { Spacer(); Button("Готово") { library.modal = nil }.keyboardShortcut(.defaultAction) }
            }
        }
    }

    @ViewBuilder private var busyList: some View {
        if !model.tally.busy.isEmpty {
            Label("Заняты обработкой и пропущены: \(model.tally.busy.prefix(5).map(model.title(for:)).joined(separator: ", "))\(model.tally.busy.count > 5 ? " и ещё \(model.tally.busy.count - 5)" : ""). Повторите позже.",
                  systemImage: "hourglass")
                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }
}
