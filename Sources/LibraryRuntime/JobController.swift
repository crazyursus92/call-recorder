import AppKit
import LibraryKit
import SwiftUI

/// Одна фоновая работа за раз: обработка записи, загрузка, проверка или удаление модели. Живёт вместе с окном, а не со встречей:
/// пользователь может листать другие записи, пока идёт обработка.
@MainActor
final class JobController: ObservableObject {
    enum Kind: Equatable { case processing, installing(ModelRef), checking, removing(ModelRef) }

    /// Работа с моделями, не привязанная к записи (баннер и лист «Модели»).
    enum ModelAction: Equatable { case install([ModelTarget]), check, remove(ModelRef, String) }
    struct ModelProblem: Equatable { var text: String; var isError: Bool; var action: ModelAction }

    struct Job: Equatable {
        var meetingID: String?
        var directory: URL?
        var kind: Kind
        var stage: String?
        var fraction: Double?
        var more = 0   // сколько моделей ещё в очереди за этой

        var title: String {
            switch kind {
            case .processing: return "Обработка: \(Formatting.stageTitle(stage))"
            case .installing(let m): return "Загрузка модели «\(m.title)»" + (more > 0 ? " (потом ещё \(more))" : "")
            case .checking: return "Проверка обновлений моделей"
            case .removing(let m): return "Удаление модели «\(m.title)»"
            }
        }
    }

    struct Notice: Equatable { var meetingID: String?; var text: String; var isError: Bool }

    @Published private(set) var job: Job?
    @Published var notice: Notice?
    @Published private(set) var modelProblem: ModelProblem?
    var onLive: ((String, ProgressEvent?) -> Void)?
    var onChanged: ((URL) -> Void)?
    /// Комплекты или каталог на диске изменились.
    var onModelsChanged: (() -> Void)?

    private let runner: ProcessRunner
    private var modelQueue: [ModelTarget] = []
    private var modelAction: ModelAction = .check
    private var afterInstall: (id: String, directory: URL)?

    init(executable: URL) {
        runner = ProcessRunner(executable: executable)
        runner.onEvent = { [weak self] in self?.received($0) }
        runner.onExit = { [weak self] in self?.finished($0) }
    }

    var isBusy: Bool { runner.isRunning }

    func job(for meetingID: String) -> Job? { job?.meetingID == meetingID ? job : nil }

    // MARK: Обработка

    func startProcessing(_ meeting: MeetingSummary, fromStage: String?) {
        guard !runner.isRunning else {
            notice = Notice(meetingID: meeting.id, text: "Сейчас выполняется другая работа. Дождитесь её окончания или отмените.", isError: true)
            return
        }
        notice = nil
        switch runner.startProcessing(directory: meeting.directory, fromStage: fromStage) {
        case .started:
            job = Job(meetingID: meeting.id, directory: meeting.directory, kind: .processing, stage: nil, fraction: nil)
        case .busy:
            notice = Notice(meetingID: meeting.id, text: "Эту запись уже обрабатывает очередь. Дождитесь результата или нажмите «Отменить».", isError: false)
        case .alreadyRunning:
            break
        case .failed(let text):
            notice = Notice(meetingID: meeting.id, text: text, isError: true)
        }
    }

    // MARK: Модели (только по явному нажатию)

    /// «Скачать модель» в карточке: после установки продолжаем обработку этой записи.
    func install(_ targets: [ModelTarget], for meeting: MeetingSummary) {
        guard !runner.isRunning, !targets.isEmpty else { return }
        notice = nil
        modelQueue = targets
        afterInstall = (meeting.id, meeting.directory)
        installNext()
    }

    /// Баннер и лист: загрузка не привязана к записи, ждущие записи подхватывает очередь основного приложения.
    func install(_ targets: [ModelTarget]) {
        guard !runner.isRunning, !targets.isEmpty else { return }
        modelProblem = nil
        modelQueue = targets
        afterInstall = nil
        installNext()
    }

    func checkModels() {
        guard !runner.isRunning else { return }
        startModelJob(.check, kind: .checking, stage: "check-models") { $0.checkModels() }
    }

    func remove(_ model: ModelRef, revision: String) {
        guard !runner.isRunning else { return }
        startModelJob(.remove(model, revision), kind: .removing(model), stage: "remove-model") {
            $0.removeModel(model, revision: revision)
        }
    }

    func retryModels() {
        switch modelProblem?.action {
        case .install(let targets)?: install(targets)
        case .check?: checkModels()
        case .remove(let model, let revision)?: remove(model, revision: revision)
        case nil: break
        }
    }

    func dismissModelProblem() { modelProblem = nil }

    /// «Отменить» в баннере и листе: только работу с моделями, обработку записи не трогает.
    func cancelModels() {
        guard runner.isRunning, job?.kind != .processing else { return }
        runner.cancel()
    }

    private func startModelJob(_ action: ModelAction, kind: Kind, stage: String,
                               _ start: (ProcessRunner) -> ProcessRunner.StartResult) {
        modelProblem = nil
        modelAction = action
        switch start(runner) {
        case .started: job = Job(kind: kind, stage: stage)
        case .failed(let text): modelProblem = ModelProblem(text: text, isError: true, action: action)
        default: break
        }
    }

    private func installNext() {
        guard let next = modelQueue.first else { return }
        let meetingID = afterInstall?.id
        modelAction = .install(modelQueue)
        switch runner.installModel(next.ref, revision: next.revision) {
        case .started:
            job = Job(meetingID: meetingID, directory: afterInstall?.directory, kind: .installing(next.ref),
                      stage: "install-model", fraction: nil, more: modelQueue.count - 1)
        case .failed(let text):
            modelQueue = []
            if let meetingID { notice = Notice(meetingID: meetingID, text: text, isError: true) }
            else { modelProblem = ModelProblem(text: text, isError: true, action: modelAction) }
        default: modelQueue = []
        }
    }

    func cancel(_ meeting: MeetingSummary) {
        if runner.isRunning, job?.meetingID == meeting.id {
            modelQueue = []
            afterInstall = nil
            runner.cancel()
            return
        }
        // Обработку запустила очередь основного приложения: найти процесс и послать ему SIGINT.
        let dir = meeting.directory, id = meeting.id
        Task.detached {
            let sent = ProcessFinder.interrupt(directory: dir)
            await MainActor.run { [weak self] in
                self?.notice = Notice(meetingID: id, text: sent > 0 ? "Отмена отправлена, этап завершится безопасно."
                                      : "Работающий процесс обработки не найден.", isError: sent == 0)
                self?.onChanged?(dir)
            }
        }
    }

    func suspendForExit() { runner.suspendForExit() }

    // MARK: События

    private func received(_ e: ProgressEvent) {
        guard var current = job else { return }
        if let stage = e.stage { current.stage = stage }
        current.fraction = e.fraction ?? current.fraction
        if e.stage != nil { job = current }
        if let id = current.meetingID, case .processing = current.kind { onLive?(id, e.stage == nil ? nil : e) }
    }

    private func finished(_ outcome: ProcessRunner.Outcome) {
        let finishedJob = job
        job = nil
        if let id = finishedJob?.meetingID { onLive?(id, nil) }
        let dir = finishedJob?.directory
        defer { if let dir { onChanged?(dir) } }

        if let kind = finishedJob?.kind, kind != .processing {
            modelFinished(outcome, kind: kind, meetingID: finishedJob?.meetingID)
            return
        }
        let id = finishedJob?.meetingID
        switch outcome.meaning {
        case .succeeded, .cancelled, .interrupted: break
        case .modelMissing: break   // состояние `blocked` уже на диске, карточка предложит скачать модель
        case .busy: notice = Notice(meetingID: id, text: "Запись уже обрабатывается другим процессом.", isError: false)
        case .failed:
            let text = outcome.lastEvent?.errorMessage ?? "Обработка завершилась с ошибкой (код \(outcome.code))."
            notice = Notice(meetingID: id, text: text, isError: true)
        }
    }

    private func modelFinished(_ outcome: ProcessRunner.Outcome, kind: Kind, meetingID: String?) {
        defer { onModelsChanged?() }
        // Успех важнее нажатой в последний миг «Отменить»; отменённый до своего обработчика SIGINT тоже отмена.
        guard outcome.meaning == .succeeded else {
            let cancelled = outcome.cancelled || outcome.meaning == .cancelled || outcome.meaning == .interrupted
            let text: String
            switch (kind, cancelled) {
            case (.checking, true): text = "Проверка обновлений отменена."
            case (.removing, true): text = "Удаление отменено."
            case (_, true): text = "Загрузка модели отменена. Уже установленные модели остались на месте."
            case (.checking, false): text = outcome.lastEvent?.errorMessage ?? "Не удалось проверить обновления (код \(outcome.code)). Проверьте сеть и повторите."
            case (.removing, false): text = outcome.lastEvent?.errorMessage ?? "Не удалось удалить модель (код \(outcome.code))."
            default: text = outcome.lastEvent?.errorMessage ?? "Не удалось скачать модель (код \(outcome.code)). Проверьте сеть и повторите."
            }
            modelQueue = []
            afterInstall = nil
            if let meetingID { notice = Notice(meetingID: meetingID, text: text, isError: !cancelled) }
            else { modelProblem = ModelProblem(text: text, isError: !cancelled, action: modelAction) }
            return
        }
        guard case .installing = kind else { return }
        if !modelQueue.isEmpty { modelQueue.removeFirst() }
        if !modelQueue.isEmpty { installNext(); return }
        guard let next = afterInstall else { return }
        afterInstall = nil
        // Очередь основного приложения тоже ждёт модель и может успеть первой — тогда вторую обработку не запускаем.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !self.runner.isRunning, !RecordingLockProbe.isHeld(next.directory),
                  let m = MeetingLoader.load(next.directory, folder: .current) else { return }
            if case .waitingModel = m.status { self.startProcessing(m, fromStage: nil) }
            else if m.status == .queued || m.status == .notProcessed { self.startProcessing(m, fromStage: nil) }
        }
    }
}
