import AppKit
import LibraryKit
import SwiftUI

/// Время и состояние воспроизведения: отдельный объект, чтобы 10 обновлений в секунду перерисовывали
/// только плеер и ленту, а не всю расшифровку.
@MainActor
final class PlaybackState: ObservableObject {
    @Published var time = 0.0
    @Published var duration = 0.0
    @Published var isPlaying = false
}

/// Подсвеченная реплика и режим «следить за воспроизведением».
@MainActor
final class TranscriptCursor: ObservableObject {
    @Published var index: Int?
    /// Куда прокручивать: текущая реплика, а в паузе речи — ближайшая предыдущая.
    var scrollTarget: Int?
    @Published var follow = true
    /// Растёт при каждой просьбе прокрутить к текущей реплике (смена реплики, клик «К текущей»).
    @Published var scrollTick = 0
}

@MainActor
final class MeetingModel: ObservableObject {
    enum Content { case loading, none, loaded(TranscriptPresentation), unavailable(String) }

    @Published private(set) var summary: MeetingSummary
    @Published private(set) var content: Content = .loading
    @Published var rate: Float = 1 { didSet { player?.setRate(rate) } }
    @Published var micVolume: Float = 1 { didSet { player?.micVolume = micVolume } }
    @Published var systemVolume: Float = 1 { didSet { player?.systemVolume = systemVolume } }

    let playback = PlaybackState()
    let cursor = TranscriptCursor()
    private(set) var player: DualPlayer?
    private weak var library: LibraryModel?
    private var transcriptStamp: String?
    private var loadTask: Task<Void, Never>?
    private var lines: [DisplayLine] = []
    /// Перемотать, когда расшифровка загрузится (переход из раздела «Люди»).
    var initialSeek: Double?

    var id: String { summary.id }
    var isReady: Bool { if case .loading = content { return false }; return true }

    init(summary: MeetingSummary, library: LibraryModel) {
        self.summary = summary
        self.library = library
        playback.duration = summary.durationSec
        if summary.hasAudio {
            let p = DualPlayer(micURL: summary.directory.appendingPathComponent("mic.m4a"),
                               systemURL: summary.directory.appendingPathComponent("system.m4a"))
            p.onTime = { [weak self] t in MainActor.assumeIsolated { self?.timeChanged(t) } }
            p.onPlayingChanged = { [weak self] on in MainActor.assumeIsolated { self?.playback.isPlaying = on } }
            p.onDuration = { [weak self] d in MainActor.assumeIsolated { if d > 0 { self?.playback.duration = d } } }
            player = p
        }
        loadTranscript()
    }

    func shutdown() {
        loadTask?.cancel()
        player?.onTime = nil; player?.onPlayingChanged = nil; player?.onDuration = nil
        player?.pause()
        player = nil
    }

    /// Запись на диске изменилась (событие файловой системы): обновить состояние и, если надо, расшифровку.
    func update(summary new: MeetingSummary) {
        let audioChanged = new.hasAudio != summary.hasAudio
        if new != summary { summary = new }
        if audioChanged, new.hasAudio, player == nil { /* дорожки появились: откроется при следующем выборе */ }
        loadTranscript()
    }

    // MARK: Расшифровка

    private func loadTranscript() {
        let url = summary.directory.appendingPathComponent("transcript.json")
        let stamp = TranscriptTextIndex.stamp(url)
        guard stamp != transcriptStamp || transcriptStamp == nil && isLoadingContent else { return }
        transcriptStamp = stamp
        loadTask?.cancel()
        guard stamp != nil else {
            content = .none; lines = []; cursor.index = nil
            if let t = initialSeek { initialSeek = nil; seek(to: t) }
            return
        }
        loadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<TranscriptPresentation, TranscriptError> in
                do { return .success(TranscriptPresenter.present(try TranscriptLoader.load(url))) }
                catch { return .failure(error as? TranscriptError ?? .corrupt) }
            }.value
            guard !Task.isCancelled, let self else { return }
            switch result {
            case .success(let p):
                self.lines = p.lines
                self.content = .loaded(p)
                if p.duration > self.playback.duration { self.playback.duration = p.duration }
                self.cursor.index = LineLocator.index(at: self.playback.time, in: p.lines, grace: 0.6)
                if let t = self.initialSeek { self.initialSeek = nil; self.seek(to: t) }
            case .failure(let e):
                self.lines = []
                self.content = .unavailable(e.localizedDescription)
            }
        }
    }

    private var isLoadingContent: Bool { if case .loading = content { return true }; return false }

    // MARK: Воспроизведение

    private func timeChanged(_ t: Double) {
        playback.time = t
        let i = LineLocator.index(at: t, in: lines, grace: 0.6)
        cursor.scrollTarget = i ?? LineLocator.index(at: t, in: lines, grace: .infinity) ?? (lines.isEmpty ? nil : 0)
        if i != cursor.index {
            cursor.index = i
            if cursor.follow { cursor.scrollTick += 1 }
        }
    }

    func togglePlay() { player?.toggle() }
    func skip(_ seconds: Double) { player?.skip(by: seconds) }

    func seek(to t: Double, resumeFollow: Bool = true) {
        if resumeFollow { cursor.follow = true }
        if let player { player.seek(to: t) } else { timeChanged(t) }
        cursor.scrollTick += 1
    }

    func followCurrent() { cursor.follow = true; cursor.scrollTick += 1 }

    // MARK: Действия

    var job: JobController.Job? { library?.jobs.job(for: summary.id) }
    var notice: JobController.Notice? {
        guard let n = library?.jobs.notice, n.meetingID == nil || n.meetingID == summary.id else { return nil }
        return n
    }
    var otherJobRunning: Bool { library?.jobs.isBusy == true && library?.jobs.job?.meetingID != summary.id }

    enum Reprocess { case all, fromNames }

    /// Повторное разделение собеседников: нужно старым записям, чтобы голос запомнился в банке.
    func process(from stage: String) { library?.jobs.startProcessing(summary, fromStage: stage) }

    func process(_ how: Reprocess?) {
        let stage: String?
        switch how {
        case nil: stage = nil
        case .all?: stage = "transcribe-mic"
        case .fromNames?: stage = "identify"
        }
        library?.jobs.startProcessing(summary, fromStage: stage)
    }

    func cancelProcessing() { library?.jobs.cancel(summary) }

    func downloadModels() {
        guard case .waitingModel(let models) = summary.status else { return }
        guard let library else { return }
        library.jobs.install(library.models.targets(for: models), for: summary)
    }

    func dismissNotice() { library?.jobs.notice = nil }

    var canProcess: Bool {
        summary.hasAudio && library?.jobs.isBusy != true && !summary.status.isRunning
    }

    func copyTranscript() {
        guard case .loaded(let p) = content else { return }
        SystemActions.current.copy(TranscriptExport.plain(p))
        library?.jobs.notice = .init(meetingID: summary.id, text: "Расшифровка скопирована.", isError: false)
    }

    func exportMarkdown() {
        guard let text = TranscriptExport.markdown(for: summary) else { return }
        guard let url = SystemActions.current.saveMarkdown(TranscriptExport.suggestedFileName(summary)) else { return }
        do { try text.write(to: url, atomically: true, encoding: .utf8) }
        catch { library?.jobs.notice = .init(meetingID: summary.id, text: "Не удалось сохранить файл: \(error.localizedDescription)", isError: true) }
    }

    func revealInFinder() { SystemActions.current.reveal(summary.directory) }

    /// Видео экрана этой встречи (настройка «Записывать экран»), если оно есть.
    var screenVideo: URL? {
        let url = summary.directory.appendingPathComponent("screen.mov")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    func openScreenVideo() { if let screenVideo { SystemActions.current.openFile(screenVideo) } }

    /// Своё название встречи (`title.json`). Пустое возвращает прежнее; копия уходит в S3 следующим проходом.
    func rename(_ text: String) {
        // Ничего не меняется: то же название или пустое, когда своего названия и так нет.
        if let normalized = MeetingTitle.normalize(text) {
            guard normalized != summary.title else { return }
        } else {
            guard MeetingTitle.read(summary.directory) != nil else { return }
        }
        do {
            try MeetingTitle.write(text, in: summary.directory)
            library?.reloadMeeting(directory: summary.directory)
            ExtrasChanged.post()
        } catch {
            library?.jobs.notice = .init(meetingID: summary.id, text: "Не удалось переименовать встречу: \(error.localizedDescription)",
                                         isError: true)
        }
    }
}

/// Основное приложение отправляет в S3 всё, кроме звука, после этого уведомления (см. AppExtras).
enum ExtrasChanged {
    static var name: Notification.Name {
        let base = "org.aozhiganov.callrecorder.extras.changed"
        let scope = ProcessInfo.processInfo.environment["CALLRECORDER_DIAGNOSTIC_SCOPE"] ?? ""
        return Notification.Name(scope.isEmpty ? base : base + ".diagnostic." + scope)
    }

    static func post() {
        DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
    }
}
