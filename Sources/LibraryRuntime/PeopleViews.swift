import LibraryKit
import SwiftUI

let voicesPrivacyNote = "Голоса хранятся только на этом Mac и никуда не отправляются."

enum PeopleText {
    static func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let m100 = n % 100, m10 = n % 10
        if m100 >= 11 && m100 <= 14 { return many }
        switch m10 { case 1: return one; case 2...4: return few; default: return many }
    }
    static func meetings(_ n: Int) -> String { "\(n) \(plural(n, "встреча", "встречи", "встреч"))" }
    static func samples(_ n: Int) -> String { "\(n) \(plural(n, "образец", "образца", "образцов"))" }
}

struct PeopleList: View {
    @ObservedObject var people: PeopleModel

    var body: some View {
        Group {
            switch people.load {
            case .idle, .loading:
                ProgressView("Читаю банк голосов…").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let text):
                VStack(spacing: 12) {
                    EmptyHint(symbol: "exclamationmark.triangle", title: "Банк голосов недоступен", text: text)
                    Button("Повторить") { people.reload() }.padding(.bottom, 16)
                }
            case .loaded:
                if people.people.isEmpty {
                    EmptyHint(symbol: "person.crop.circle.badge.questionmark", title: "Банк голосов пуст",
                              text: "Откройте встречу и нажмите на имя собеседника: назовите его, и голос запомнится. В следующих встречах имя подставится само.")
                } else if people.ranked.isEmpty {
                    EmptyHint(symbol: "magnifyingglass", title: "Никого не найдено", text: "Измените запрос.")
                } else {
                    List(selection: $people.selected) {
                        ForEach(people.ranked) { p in
                            HStack(spacing: 8) {
                                Avatar(name: p.name, color: Avatar.neutral)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(p.name).font(.body.weight(.semibold)).lineLimit(1)
                                    Text(([PeopleText.meetings(p.recordingCount)] + (p.aliases.isEmpty ? [] : [p.aliases.joined(separator: ", ")])).joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            .padding(.vertical, 4)
                            .tag(p.id)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(p.name), \(PeopleText.meetings(p.recordingCount))"
                                                + (p.aliases.isEmpty ? "" : ", псевдонимы: \(p.aliases.joined(separator: ", "))"))
                        }
                    }
                    .listStyle(.sidebar)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PeopleDetailHost: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var people: PeopleModel

    var body: some View {
        if let person = people.person(people.selected) {
            PersonDetailView(library: library, person: person).id(person.id)
        } else {
            EmptyHint(symbol: "person.2", title: "Люди",
                      text: (people.load == .loaded && people.people.isEmpty
                             ? "Здесь появятся люди, которых вы назовёте во встречах. "
                             : "Выберите человека слева: здесь его образцы голоса, псевдонимы и встречи. ") + voicesPrivacyNote)
        }
    }
}

struct PersonDetailView: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var people: PeopleModel
    let person: Person
    @State private var editing = false
    @State private var draftName = ""
    @State private var newAlias = ""
    @State private var message: String?
    @ObservedObject private var fragments: FragmentState

    init(library: LibraryModel, person: Person) {
        self.library = library
        self.people = library.people
        self.person = person
        _fragments = ObservedObject(wrappedValue: library.fragmentState)
    }

    var body: some View {
        Form {
            Section { header }
            Section {
                ForEach(person.aliases, id: \.self) { alias in
                    LabeledContent(alias) {
                        Button { saveAliases(current.aliases.filter { $0 != alias }) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).accessibilityLabel("Убрать псевдоним \(alias)")
                    }
                }
                HStack {
                    TextField("Новый псевдоним", text: $newAlias, prompt: Text("Добавить псевдоним")).labelsHidden()
                        .textFieldStyle(.plain).onSubmit(addAlias)
                    Button(action: addAlias) { Image(systemName: "plus.circle.fill") }
                        .buttonStyle(.borderless).disabled(NameCheck.clean(newAlias).isEmpty).accessibilityLabel("Добавить псевдоним")
                }
            } header: {
                Text("Псевдонимы")
            } footer: {
                Text("Другие имена этого человека: они учитываются при поиске и не дают создать дубликат.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                if person.samples.isEmpty {
                    Text("Образцов пока нет. Голос запоминается, когда вы называете этого человека во встрече, обработанной новой версией.")
                        .foregroundStyle(.secondary)
                }
                ForEach(person.samples) { SampleRow(library: library, fragments: fragments, sample: $0) }
            } header: {
                Text("Образцы голоса")
            } footer: {
                Label(voicesPrivacyNote, systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, maxHeight: .infinity)
        .toolbar {
            Menu {
                Button { startRename() } label: { Label("Переименовать", systemImage: "pencil") }
                Menu {
                    ForEach(people.people.filter { $0.id != person.id }) { other in
                        Button(other.name) { library.modal = .mergePeople(source: person, target: other) }
                    }
                } label: { Label("Объединить с…", systemImage: "arrow.triangle.merge") }
                    .disabled(people.people.count < 2)
                Divider()
                Button(role: .destructive) { library.modal = .deletePerson(person) } label: { Label("Удалить…", systemImage: "trash") }
            } label: { Label("Ещё", systemImage: "ellipsis") }
            .menuIndicator(.hidden)
            .disabled(people.busy)
            .help("Переименовать, объединить, удалить")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                Avatar(name: person.name, color: Avatar.neutral, size: 64)
                VStack(alignment: .leading, spacing: 4) {
                    if editing {
                        HStack {
                            TextField("Имя", text: $draftName).textFieldStyle(.roundedBorder).labelsHidden()
                                .onSubmit(commitRename).accessibilityLabel("Имя человека")
                            Button("Сохранить", action: commitRename).prominent()
                                .disabled(NameCheck.clean(draftName).isEmpty || people.busy)
                            Button("Отмена") { editing = false }.keyboardShortcut(.cancelAction)
                        }
                    } else {
                        Text(person.name).font(.title.weight(.bold))
                    }
                    Text("\(PeopleText.meetings(person.recordingCount)) · \(PeopleText.samples(person.samples.count)) голоса")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if !editing {
                    Button { library.showMeetings(with: person.id) } label: { Label("Встречи", systemImage: "list.bullet") }
                        .prominent().controlSize(.large).help("Встречи с этим человеком")
                }
            }
            if let message { Label(message, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange) }
        }
        .padding(.vertical, 4)
    }

    private func startRename() { draftName = person.name; editing = true }

    private func commitRename() {
        let name = NameCheck.clean(draftName)
        guard !name.isEmpty else { return }
        if name == current.name { editing = false; return }
        let id = person.id
        Task {
            let r = await people.perform { await $0.rename(person: id, name: name) }
            switch r {
            case .success: editing = false; message = nil; library.offerRefresh()
            case .failure(let f): message = f.userText
            }
        }
    }

    /// Свежая запись из банка: замыкания `onSubmit` могут держать `person` с прежними псевдонимами.
    private var current: Person { people.person(person.id) ?? person }

    private func addAlias() {
        let a = NameCheck.clean(newAlias)
        guard !a.isEmpty, !current.aliases.contains(a) else { newAlias = ""; return }
        saveAliases(current.aliases + [a])
        newAlias = ""
    }

    private func saveAliases(_ list: [String]) {
        let id = person.id, name = current.name
        Task {
            let r = await people.perform { await $0.rename(person: id, name: name, aliases: list) }
            if case .failure(let f) = r { message = f.userText } else { message = nil }
        }
    }
}

struct SampleRow: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var fragments: FragmentState
    let sample: VoiceSample

    private var meeting: MeetingSummary? { library.meetings.first { $0.id == sample.recordingID } }
    private var span: TranscriptInterval? { FragmentPicker.pick(sample.intervals) }
    private var key: String { "sample:" + sample.id }
    private var playing: Bool { fragments.currentKey == key }

    var body: some View {
        HStack(spacing: 12) {
            Button { toggle() } label: {
                Image(systemName: playing ? "stop.circle.fill" : "play.circle.fill").font(.title).foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain).disabled(meeting == nil || span == nil)
            .help(meeting == nil ? "Запись недоступна: её нет в папках библиотеки" : "Прослушать образец")
            .accessibilityLabel(playing ? "Остановить образец" : "Прослушать образец")
            VStack(alignment: .leading, spacing: 4) {
                Text(meeting?.title ?? "Запись недоступна").lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { if let span { library.open(meetingID: sample.recordingID, seek: span.start) } } label: {
                Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless).imageScale(.large)
            .disabled(meeting == nil || span == nil)
            .help("Перейти к месту").accessibilityLabel("Перейти к месту")
        }
        .accessibilityElement(children: .contain)
    }

    private var detail: String {
        var parts: [String] = []
        if let m = meeting { parts.append(DateText.short(m.startedAt)) }
        if let s = span { parts.append("\(Formatting.clock(s.start))–\(Formatting.clock(s.end))") }
        parts.append("чистой речи \(Int(sample.cleanSeconds.rounded())) с")
        parts.append(sample.source == "manual" ? "назначено вручную" : "подтверждено")
        return parts.joined(separator: " · ")
    }

    private func toggle() {
        if playing { library.fragments.stop(); return }
        guard let m = meeting, let s = span else { return }
        library.detail?.player?.pause()
        library.fragments.play(key: key, url: m.directory.appendingPathComponent("system.m4a"), start: s.start, end: s.end)
    }
}
