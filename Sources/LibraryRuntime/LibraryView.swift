import AppKit
import LibraryKit
import SwiftUI

/// Новый вид библиотеки: боковая панель «Встречи / Люди», поиск и кнопки в системном тулбаре.
struct LibraryRootView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject private var models: ModelsCenter
    @ObservedObject private var people: PeopleModel
    @ObservedObject private var recorder: RecorderCenter

    init(model: LibraryModel) {
        self.model = model
        _models = ObservedObject(wrappedValue: model.models)
        _people = ObservedObject(wrappedValue: model.people)
        _recorder = ObservedObject(wrappedValue: model.recorder)
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(model: model, people: model.people)
                .navigationSplitViewColumnWidth(min: 264, ideal: 304, max: 420)
        } detail: {
            VStack(spacing: 0) {
                RecorderBanner(recorder: recorder)
                ModelsBanner(models: models, jobs: model.jobs)
                detail
            }
            .toolbar {
                if recorder.isAvailable {
                    ToolbarItemGroup(placement: .navigation) {
                        RecordToolbarButton(recorder: recorder)
                        RecorderMenu(recorder: recorder)
                    }
                }
            }
            .navigationTitle(model.section == .people ? "Люди" : "Встречи")
            .navigationSubtitle(subtitle)
        }
        .searchable(text: query, placement: .toolbar,
                    prompt: model.section == .people ? "Имя или псевдоним" : "Название, итоги и текст")
        .modifier(SearchFocus(token: model.searchFocusToken))
        .frame(minWidth: 820, minHeight: 520)
        .overlay { ModalHost(library: model) }
        .sheet(isPresented: $models.isPresented) { ModelsView(models: models, jobs: model.jobs) }
    }

    private var subtitle: String {
        if model.section == .people {
            let n = people.people.count
            return "\(n) \(PeopleText.plural(n, "человек", "человека", "человек"))"
        }
        let shown = model.visible.count, all = model.meetings.count
        return shown == all ? PeopleText.meetings(all) : "\(shown) из \(all)"
    }

    private var query: Binding<String> {
        Binding(get: { model.section == .people ? people.query : model.query },
                set: { if model.section == .people { people.query = $0 } else { model.query = $0 } })
    }

    @ViewBuilder private var detail: some View {
        if model.section == .people {
            PeopleDetailHost(library: model, people: model.people)
        } else if !model.isLoading, model.meetings.isEmpty {
            // Одно пустое состояние на окно, а не два рядом.
            VStack(spacing: 8) {
                Image(systemName: "waveform.badge.mic").font(.largeTitle).foregroundStyle(.tertiary).accessibilityHidden(true)
                Text("Записей пока нет").font(.headline)
                Text("Встречи появятся после первой записи звонка. Готовый аудиофайл можно загрузить или перетащить в боковую панель.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Загрузить аудиофайл…") { model.importer.choose(for: model) }
                    .prominent().controlSize(.large).padding(.top, 8)
            }
            .frame(maxWidth: 400).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let detail = model.detail {
            MeetingDetailView(model: detail, library: model).id(detail.id)
        } else {
            EmptyHint(symbol: "text.bubble", title: "Выберите встречу",
                      text: "Слушайте запись и читайте расшифровку. Пробел — пуск и пауза.")
        }
    }
}

/// ⌘F: поле поиска живёт в системном тулбаре.
private struct SearchFocus: ViewModifier {
    let token: Int
    func body(content: Content) -> some View {
        content.onChange(of: token) { _, _ in
            // Фоновому процессу (проверка нажатий) система ключевое окно не отдаёт: тогда берём любое со строкой поиска.
            let windows = [NSApp.keyWindow].compactMap { $0 } + NSApp.windows
            let item = windows.lazy.compactMap { $0.toolbar?.items.compactMap { $0 as? NSSearchToolbarItem }.first }.first
            item?.beginSearchInteraction()
        }
    }
}

struct SidebarView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var people: PeopleModel

    var body: some View {
        Group {
            if model.section == .people { PeopleList(people: people) }
            else { meetings }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Picker("Раздел", selection: $model.section) {
                Text("Встречи").tag(LibraryModel.Section.meetings)
                Text("Люди").tag(LibraryModel.Section.people)
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.large)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .accessibilityLabel("Раздел библиотеки")
        }
        .toolbar {
            if model.section == .meetings {
                filterMenu
                Button { model.importer.choose(for: model) } label: { Label("Загрузить аудиофайл", systemImage: "plus") }
                    .help("Загрузить аудиофайл, например с диктофона iPhone (⌘O). Файл можно перетащить в список.")
            }
        }
    }

    private var filterMenu: some View {
        Menu {
            Picker("Приложение", selection: $model.appFilter) {
                Text("Все приложения").tag(String?.none)
                ForEach(model.apps, id: \.bundle) { Text($0.name).tag(Optional($0.bundle)) }
            }
            .pickerStyle(.inline)
            if !model.filterablePeople.isEmpty || model.personFilter != nil {
                Picker("Участник", selection: $model.personFilter) {
                    Text("Все люди").tag(String?.none)
                    ForEach(model.filterablePeople, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                }
                .pickerStyle(.inline)
            }
        } label: {
            Label("Фильтр", systemImage: model.appFilter == nil && model.personFilter == nil
                  ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
        .menuIndicator(.hidden)
        .help("Фильтр по приложению и участнику")
    }

    private var meetings: some View {
        Group {
            if model.isLoading {
                ProgressView("Читаю записи…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.meetings.isEmpty {
                List {}.listStyle(.sidebar)   // пустое состояние показано справа
            } else if model.visible.isEmpty {
                EmptyHint(symbol: "magnifyingglass", title: "Ничего не найдено", text: "Измените запрос или фильтр.")
            } else {
                List(selection: $model.selection) {
                    ForEach(DayGroup.split(model.visible)) { group in
                        Section(group.id) {
                            ForEach(group.meetings) { m in
                                MeetingRow(meeting: m, chain: model.chain[m.id], live: model.live[m.id],
                                              people: model.participantNames(m.id)).tag(m.id)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 4) {
                if let problem = model.folderProblem {
                    Label(problem, systemImage: "externaldrive.badge.exclamationmark")
                        .font(.caption).foregroundStyle(.orange).padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.isIndexing, !model.query.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Индексирую расшифровки…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 4)
                }
                ImportStatus(center: model.importer)
            }
        }
        .dropDestination(for: URL.self) { files, _ in
            model.importer.add(files, to: model)
            return files.contains(where: \.isFileURL)
        }
    }
}

struct MeetingRow: View {
    let meeting: MeetingSummary
    let chain: LibraryModel.ChainPosition?
    let live: ProgressEvent?
    var people: [String] = []

    private var status: ProcessingStatus {
        if let live, live.stage != nil, meeting.status.isRunning || meeting.status == .queued || meeting.status == .notProcessed || meeting.status == .interrupted {
            return .running(stage: live.stage, fraction: live.fraction)
        }
        return meeting.status
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(meeting.title).font(.body.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if let chain {
                    Label("\(chain.index)/\(chain.count)", systemImage: "link").font(.caption).foregroundStyle(.secondary)
                        .help("Часть \(chain.index) из \(chain.count) одной встречи")
                }
            }
            Text("\(DayGroup.rowDate(meeting.startedAt)) · \(Formatting.duration(meeting.durationSec)) · \(meeting.appName)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            // «Готово» — обычное состояние, его не повторяем в каждой строке.
            if status != .ready {
                StatusMark(text: status.label, symbol: status.symbol, color: tint)
            }
            if !people.isEmpty {
                HStack(spacing: 4) {
                    HStack(spacing: -4) {
                        ForEach(people.prefix(3), id: \.self) { Avatar(name: $0, color: Avatar.neutral, size: 20) }
                    }
                    Text(peopleText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(meeting.title), \(DateText.long(meeting.startedAt)), \(Formatting.duration(meeting.durationSec)), \(meeting.appName), \(status.label)"
                            + (chain.map { ", часть \($0.index) из \($0.count)" } ?? "")
                            + (people.isEmpty ? "" : ", участники: \(people.joined(separator: ", "))"))
    }

    private var tint: Color {
        switch status.tone {
        case .error, .warning: return .orange   // красный оставлен для записи и удаления
        case .progress: return .accentColor
        default: return .secondary
        }
    }

    private var peopleText: String {
        let first = people.prefix(2).map { $0.split(separator: " ").first.map(String.init) ?? $0 }.joined(separator: ", ")
        return people.count > 2 ? "\(first) +\(people.count - 2)" : first
    }
}
