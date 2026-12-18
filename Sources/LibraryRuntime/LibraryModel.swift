import AppKit
import Combine
import LibraryKit
import SwiftUI

/// Список встреч, фильтры, выбранная встреча. Чтение с диска — в фоне, на главном потоке только присвоение.
@MainActor
final class LibraryModel: ObservableObject {
    @Published private(set) var meetings: [MeetingSummary] = []
    @Published private(set) var visible: [MeetingSummary] = []
    @Published private(set) var chain: [String: ChainPosition] = [:]
    @Published private(set) var isLoading = true
    @Published private(set) var isIndexing = false
    @Published private(set) var folderProblem: String?
    @Published private(set) var detail: MeetingModel?
    /// Живой прогресс запущенной отсюда обработки (id → событие): строки списка показывают проценты.
    @Published private(set) var live: [String: ProgressEvent] = [:]
    @Published var selection: String? { didSet { if selection != oldValue { selectionChanged() } } }
    @Published var query = "" { didSet { if query != oldValue { scheduleSearch() } } }
    @Published var appFilter: String? { didSet { recompute() } }
    @Published var searchFocusToken = 0
    @Published var section: Section = .meetings { didSet { if section != oldValue { sectionChanged() } } }
    @Published var modal: Modal?
    @Published var personFilter: String? { didSet { recompute() } }
    /// Названные участники встреч: имена в строках списка и фильтр по человеку.
    @Published private(set) var participants: [String: [Participant]] = [:]

    enum Section: String, CaseIterable { case meetings, people }

    struct ChainPosition: Equatable { var index: Int; var count: Int }

    private(set) var folders: LibraryFolders
    private let index = TranscriptTextIndex()
    private let monitor = FolderMonitor()
    private var textMatches: Set<String> = []
    private var generation = 0
    private var indexGeneration = 0
    private var searchTask: Task<Void, Never>?
    private var pendingDirs: Set<URL> = []
    private var refreshScheduled = false
    let jobs: JobController
    let importer = ImportCenter()
    let models = ModelsCenter()
    let recorder = RecorderCenter()
    let people: PeopleModel
    let fragments = FragmentPlayer()
    let fragmentState = FragmentState()
    private var pendingSeek: (id: String, time: Double)?

    init(folders: LibraryFolders = .resolve(), executable: URL, voicesExecutable: URL? = nil) {
        self.folders = folders
        people = PeopleModel(client: VoicesClient(executable: voicesExecutable ?? executable))
        jobs = JobController(executable: executable)
        let state = fragmentState
        fragments.onChanged = { [weak self] in state.currentKey = self?.fragments.currentKey }
        jobs.onLive = { [weak self] id, event in self?.setLive(event, for: id) }
        jobs.onChanged = { [weak self] dir in self?.refresh([dir]) }
        // Статус «Ждёт модель» считается при чтении записи: после установки или удаления перечитываем.
        jobs.onModelsChanged = { [weak self] in
            self?.models.refresh()
            self?.reload()
        }
    }

    func start() {
        restartMonitor()
        reload()
        models.refresh()
    }

    func stop() {
        monitor.stop()
        importer.cancel()
        fragments.stop()
        detail?.shutdown()
        jobs.suspendForExit()
    }

    // MARK: Загрузка

    func reload() {
        generation += 1
        let g = generation, f = folders
        folderProblem = Self.problem(f.current)
        if meetings.isEmpty { isLoading = true }
        Task.detached(priority: .userInitiated) { [weak self] in
            let list = MeetingScanner.scan(f)
            await MainActor.run { [weak self] in
                guard let self, self.generation == g else { return }
                self.apply(list)
            }
        }
    }

    private func apply(_ list: [MeetingSummary]) {
        meetings = list
        isLoading = false
        recompute()
        if let id = selection {
            if let current = detail, current.summary.id == id {
                if let m = list.first(where: { $0.id == id }) { current.update(summary: m) }
            } else { selectionChanged() }
        }
        reindex()
    }

    /// Окно снова стало активным: папки в настройках могли смениться.
    func foldersMayHaveChanged() {
        models.refresh()
        let now = LibraryFolders.resolve()
        guard now != folders else { return }
        folders = now
        restartMonitor()
        reload()
    }

    private func restartMonitor() {
        monitor.start(folders: folders.all.map(\.0)) { [weak self] dirs in
            Task { @MainActor [weak self] in self?.queueRefresh(dirs) }
        }
    }

    /// События файловой системы объединяются: одна перечитка на пачку.
    func queueRefresh(_ dirs: Set<URL>) {
        pendingDirs.formUnion(dirs)
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            self?.flushRefresh()
        }
    }

    func refresh(_ dirs: [URL]) { queueRefresh(Set(dirs)) }

    private func flushRefresh() {
        refreshScheduled = false
        let dirs = pendingDirs
        pendingDirs = []
        guard !dirs.isEmpty else { return }
        let currentPath = folders.current.resolvingSymlinksInPath().path
        Task.detached(priority: .userInitiated) {
            let formatter = ISO8601DateFormatter()
            var updated: [MeetingSummary] = []
            var removed: [String] = []
            for dir in dirs {
                let kind: FolderKind = dir.deletingLastPathComponent().resolvingSymlinksInPath().path == currentPath ? .current : .previous
                if FileManager.default.fileExists(atPath: dir.path),
                   let m = MeetingLoader.load(dir, folder: kind, formatter: formatter) { updated.append(m) }
                else { removed.append(dir.lastPathComponent) }
            }
            let found = updated, gone = removed
            await MainActor.run { [weak self] in self?.merge(found, removed: gone) }
        }
    }

    private func merge(_ updated: [MeetingSummary], removed: [String]) {
        var byID = Dictionary(meetings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for id in removed { byID[id] = nil }
        for m in updated { byID[m.id] = m }
        apply(byID.values.sorted { $0.startedAt != $1.startedAt ? $0.startedAt > $1.startedAt : $0.id > $1.id })
    }

    // MARK: Поиск и фильтры

    private func scheduleSearch() {
        searchTask?.cancel()
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self else { return }
            self.textMatches = self.index.matches(query: self.query)
            self.recompute()
        }
    }

    private func reindex() {
        indexGeneration += 1
        let g = indexGeneration
        let list = meetings
        isIndexing = true
        let index = self.index
        Task.detached(priority: .utility) {
            index.update(list)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.indexGeneration == g { self.isIndexing = false }
                self.textMatches = self.index.matches(query: self.query)
                self.participants = index.participants()
                self.recompute()
            }
        }
    }

    private func recompute() {
        var personMatches = Set<String>()
        if let p = personFilter { personMatches = Set(participants.filter { $0.value.contains { $0.personID == p } }.keys) }
        visible = MeetingFiltering.apply(meetings, filter: .init(query: query, appBundle: appFilter, personID: personFilter),
                                         textMatches: textMatches, personMatches: personMatches)
        var info: [String: ChainPosition] = [:]
        for m in meetings where m.split != nil && info[m.id] == nil {
            let parts = SplitChain.parts(of: m.id, in: meetings)
            for (i, p) in parts.enumerated() { info[p.id] = ChainPosition(index: i + 1, count: parts.count) }
        }
        chain = info
    }

    var apps: [(bundle: String, name: String)] { MeetingFiltering.apps(meetings) }

    /// Люди, которые встречаются в расшифровках с привязкой к банку: для фильтра списка.
    var filterablePeople: [(id: String, name: String)] {
        var names: [String: String] = [:]
        for list in participants.values { for p in list { if let id = p.personID, names[id] == nil { names[id] = p.name } } }
        return names.map { ($0.key, $0.value) }.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    func participantNames(_ id: String) -> [String] { participants[id]?.map(\.name) ?? [] }

    // MARK: Выбор

    private func selectionChanged() {
        fragments.stop()
        detail?.shutdown()
        detail = nil
        guard let id = selection, let m = meetings.first(where: { $0.id == id }) else { return }
        let d = MeetingModel(summary: m, library: self)
        if let p = pendingSeek, p.id == id { d.initialSeek = p.time; pendingSeek = nil }
        detail = d
    }

    private func sectionChanged() {
        fragments.stop()
        if section == .people { people.reload() }
    }

    /// «Перейти к месту»: открыть встречу и перемотать к моменту образца.
    func open(meetingID id: String, seek time: Double) {
        section = .meetings
        if selection == id, let d = detail { d.seek(to: time); return }
        pendingSeek = (id, time)
        open(meetingID: id)
    }

    func showMeetings(with personID: String) {
        personFilter = personID
        query = ""
        appFilter = nil
        section = .meetings
    }

    /// Расшифровка изменилась (назначено имя): перечитать каталог без ожидания события файловой системы.
    func reloadMeeting(directory: URL) { refresh([directory]) }

    func offerRefresh(excluding id: String? = nil) {
        let list = RefreshPlanner.candidates(meetings, excluding: id.map { [$0] } ?? [])
        guard !list.isEmpty else { return }
        modal = .refresh(RefreshModel(meetings: list, library: self))
    }

    /// Открыть встречу по ссылке; если её ещё нет в списке (только что записана), перечитать папки.
    func open(meetingID id: String) {
        guard MeetingID.isValid(id) else { return }
        section = .meetings
        if meetings.contains(where: { $0.id == id }) { selection = id; return }
        reload()
        Task { @MainActor [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let self, self.meetings.contains(where: { $0.id == id }) { self.selection = id; return }
            }
        }
    }

    /// Файл загружен как запись: показать её и передать основному приложению (meta.json, обработка, выгрузка).
    func imported(_ directory: URL, select: Bool) {
        refresh([directory])
        if select { open(meetingID: directory.lastPathComponent) }
        let token = ProcessInfo.processInfo.environment[LibraryApp.tokenEnv] ?? ""
        guard token.isEmpty else {
            DistributedNotificationCenter.default().postNotificationName(
                LibraryApp.controlCommand, object: nil,
                userInfo: ["cmd": "recordingImported", "id": directory.lastPathComponent, "token": token], deliverImmediately: true)
            return
        }
        // Окно запущено без основного приложения: обрабатываем сами, если свободны.
        if !jobs.isBusy, let meeting = MeetingLoader.load(directory, folder: .current) { jobs.startProcessing(meeting, fromStage: nil) }
    }

    func setLive(_ event: ProgressEvent?, for id: String) {
        if let event { live[id] = event } else { live[id] = nil }
    }

    func parts(of id: String) -> [MeetingSummary] { SplitChain.parts(of: id, in: meetings) }

    func focusSearch() { searchFocusToken += 1 }

    private static func problem(_ url: URL) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return "Папка записей недоступна: \(url.path)"
        }
        return isDir.boolValue ? nil : "Папка записей — не каталог: \(url.path)"
    }
}


/// Что сейчас звучит из коротких фрагментов: отдельный объект, чтобы перерисовывались только кнопки прослушивания.
@MainActor
final class FragmentState: ObservableObject {
    @Published var currentKey: String?
}
