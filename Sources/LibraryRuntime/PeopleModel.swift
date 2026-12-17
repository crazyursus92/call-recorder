import AppKit
import LibraryKit
import SwiftUI

/// Банк голосов глазами окна: список людей и операции над ними. Все обращения к `--voices` идут вне главного потока.
@MainActor
final class PeopleModel: ObservableObject {
    enum Load: Equatable { case idle, loading, loaded, failed(String) }

    @Published private(set) var people: [Person] = []
    @Published private(set) var load: Load = .idle
    @Published private(set) var busy = false
    @Published var selected: String?
    @Published var query = ""

    let client: VoicesClient

    init(client: VoicesClient) { self.client = client }

    var ranked: [Person] { PeopleSearch.rank(people, query: query) }
    func person(_ id: String?) -> Person? { id.flatMap { id in people.first { $0.id == id } } }

    func reload() {
        if people.isEmpty { load = .loading }
        Task { await refresh() }
    }

    func refresh() async {
        switch await client.list() {
        case .success(let list):
            people = list
            load = .loaded
            if let s = selected, !list.contains(where: { $0.id == s }) { selected = nil }
        case .failure(let f):
            load = .failed(f.userText)
        }
    }

    /// Операция над банком; после неё список всегда перечитывается (в том числе после `not_found`).
    func perform<T>(_ op: @escaping @Sendable (VoicesClient) async -> Result<T, VoicesFailure>) async -> Result<T, VoicesFailure> {
        busy = true
        let result = await op(client)
        await refresh()
        busy = false
        return result
    }
}

/// Окно-карточка поверх содержимого: рисуется внутри окна, поэтому видна и на снимке окна.
enum Modal: Identifiable {
    case whoIs(WhoIsModel)
    case deletePerson(Person)
    case mergePeople(source: Person, target: Person)
    case refresh(RefreshModel)

    var id: String {
        switch self {
        case .whoIs(let m): return "who-\(m.meetingID)-\(m.speaker.id)"
        case .deletePerson(let p): return "del-\(p.id)"
        case .mergePeople(let s, let t): return "merge-\(s.id)-\(t.id)"
        case .refresh(let r): return "refresh-\(r.id)"
        }
    }
}

// MARK: «Кто это?»

@MainActor
final class WhoIsModel: ObservableObject {
    enum Stage { case choose, working, saved(Saved) }
    struct Saved {
        var name: String?
        var cleared: Bool
        var outcome: AssignOutcome
        var othersToRefresh: Int
    }

    let speaker: SpeakerInfo
    let meetingID: String
    let directory: URL
    @Published var query = ""
    @Published private(set) var stage: Stage = .choose
    @Published private(set) var error: String?
    /// Уже существующие люди с таким именем: предлагаются вместо создания дубликата.
    @Published private(set) var duplicates: [PersonCandidate] = []
    @Published private(set) var embeddingStatus: EmbeddingStatus?

    private unowned let library: LibraryModel
    private unowned let meeting: MeetingModel
    private var pendingConfirm = false     // дубликат найден при подтверждении гипотезы, а не при вводе имени
    private var pendingName = ""

    init(speaker: SpeakerInfo, meeting: MeetingModel, library: LibraryModel) {
        self.speaker = speaker
        self.meeting = meeting
        self.library = library
        meetingID = meeting.id
        directory = meeting.summary.directory
    }

    var fragment: TranscriptInterval? { FragmentPicker.pick(speaker.intervals) }
    var matches: [Person] { PeopleSearch.rank(library.people.people, query: query) }
    var typedName: String { NameCheck.clean(query) }
    var isWorking: Bool { if case .working = stage { return true }; return false }
    var hasName: Bool { speaker.rawName != nil }

    func onAppear() {
        guard library.people.load == .idle else { return }
        library.people.reload()
    }

    /// Статус векторов узнаём заранее, чтобы сразу предупредить про старую запись.
    func inspect() {
        let dir = directory, id = speaker.id
        Task {
            if case .success(let map) = await library.people.client.inspect(directory: dir) { embeddingStatus = map[id] }
        }
    }

    // MARK: Прослушивание

    func togglePlay() {
        let key = fragmentKey
        if library.fragments.currentKey == key { library.fragments.stop(); return }
        guard let f = fragment else { return }
        meeting.player?.pause()
        library.fragments.play(key: key, url: directory.appendingPathComponent("system.m4a"), start: f.start, end: f.end)
    }

    var fragmentKey: String { "who:\(meetingID)/\(speaker.id)" }

    func stopFragment() { if library.fragments.currentKey == fragmentKey { library.fragments.stop() } }

    // MARK: Назначение

    func choose(_ person: Person) { run(.choose(.person(person.id), name: person.name)) }

    /// Новый человек. Если имя уже есть в банке, сначала предлагаем существующего.
    func createNew(force: Bool = false) {
        let name = typedName
        guard !name.isEmpty else { return }
        if !force {
            let same = NameCheck.existing(named: name, in: library.people.people)
            if !same.isEmpty {
                pendingConfirm = false; pendingName = name
                duplicates = same.map { PersonCandidate(id: $0.id, name: $0.name, aliases: $0.aliases) }
                return
            }
        }
        run(.choose(.newName(name), name: name, createNew: force))
    }

    func confirmGuess(force: Bool = false) {
        guard speaker.isGuess, let name = speaker.rawName else { return }
        if !force, speaker.personID == nil {
            let same = NameCheck.existing(named: name, in: library.people.people)
            if !same.isEmpty {
                pendingConfirm = true; pendingName = name
                duplicates = same.map { PersonCandidate(id: $0.id, name: $0.name, aliases: $0.aliases) }
                return
            }
        }
        run(.confirm(createNew: force, name: name))
    }

    func useExisting(_ c: PersonCandidate) {
        if pendingConfirm { run(.confirmPerson(c.id, name: c.name)) } else { run(.choose(.person(c.id), name: c.name)) }
    }

    func createAnyway() {
        if pendingConfirm { run(.confirm(createNew: true, name: pendingName)) }
        else { run(.choose(.newName(pendingName), name: pendingName, createNew: true)) }
    }

    func clearName() { run(.clear) }

    func dismissDuplicates() { duplicates = [] }

    func reprocessDiarization() { meeting.process(from: "diarize"); library.modal = nil }

    func offerRefresh() { library.offerRefresh(excluding: meetingID) }

    private enum Action {
        case choose(VoiceTarget, name: String, createNew: Bool = false)
        case confirm(createNew: Bool, name: String)
        case confirmPerson(String, name: String)
        case clear
    }

    private func run(_ action: Action) {
        stopFragment()
        error = nil
        duplicates = []
        stage = .working
        let dir = directory, id = speaker.id
        let shownName: String?
        switch action {
        case .choose(_, let n, _), .confirm(_, let n), .confirmPerson(_, let n): shownName = n
        case .clear: shownName = nil
        }
        Task {
            let result: Result<AssignOutcome, VoicesFailure> = await library.people.perform { client in
                switch action {
                case .choose(let target, _, let force): return await client.assign(directory: dir, speaker: id, target: target, createNew: force)
                case .confirm(let force, _): return await client.confirm(directory: dir, speaker: id, createNew: force)
                case .confirmPerson(let pid, _): return await client.confirm(directory: dir, speaker: id, target: .person(pid))
                case .clear: return await client.clear(directory: dir, speaker: id)
                }
            }
            switch result {
            case .success(let outcome):
                if let s = outcome.embeddingStatus { embeddingStatus = s }
                let others = RefreshPlanner.candidates(library.meetings, excluding: [meetingID]).count
                let isClear: Bool = { if case .clear = action { return true }; return false }()
                stage = .saved(Saved(name: shownName, cleared: isClear, outcome: outcome, othersToRefresh: others))
                library.reloadMeeting(directory: dir)
            case .failure(let f):
                stage = .choose
                if f.isDuplicate {
                    pendingConfirm = { if case .confirm = action { return true }; return false }()
                    pendingName = shownName ?? typedName
                    let known = NameCheck.existing(named: pendingName, in: library.people.people).map { PersonCandidate(id: $0.id, name: $0.name, aliases: $0.aliases) }
                    duplicates = f.candidates.isEmpty ? known : f.candidates
                    if duplicates.isEmpty { error = f.userText }
                } else {
                    error = f.userText
                }
            }
        }
    }
}

// MARK: «Обновить другие встречи»

@MainActor
final class RefreshModel: ObservableObject, Identifiable {
    enum Phase { case offer, running, done }
    let id = UUID().uuidString
    let meetings: [MeetingSummary]
    @Published private(set) var phase: Phase = .offer
    @Published private(set) var tally: RefreshTally
    private unowned let library: LibraryModel
    private var cancelled = false

    init(meetings: [MeetingSummary], library: LibraryModel) {
        self.meetings = meetings
        self.library = library
        tally = RefreshTally(total: meetings.count)
    }

    func title(for id: String) -> String { meetings.first { $0.id == id }?.title ?? id }

    func start() {
        guard phase == .offer else { return }
        phase = .running
        cancelled = false
        let batches = RefreshPlanner.batches(meetings.map(\.directory))
        let client = library.people.client
        Task {
            for batch in batches {
                if cancelled { break }
                switch await client.refresh(directories: batch) {
                case .success(let items): tally.add(items)
                case .failure(let f): tally.addBatchFailure(batch, failure: f)
                }
            }
            phase = .done
            library.reload()
        }
    }

    /// Остановить после текущей пачки: начатое `--voices` не прерываем.
    func cancel() { cancelled = true }
    var wasCancelled: Bool { cancelled }
}
