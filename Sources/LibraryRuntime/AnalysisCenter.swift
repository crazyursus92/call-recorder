import AnalysisKit
import AppKit
import LibraryKit
import LLMKit

/// Разбор расшифровок: один на окно. Не прерывается, если закрыть лист или открыть другую встречу.
@MainActor
final class AnalysisCenter: ObservableObject {
    static let shared = AnalysisCenter()
    private static let serviceKey = "analysisService"

    struct Running: Equatable { var meetingID: String; var meetingTitle: String; var templateID: String; var service: AnalysisService; var startedAt: Date }
    struct Failure: Equatable { var meetingID: String; var templateID: String; var text: String }
    struct Stored: Equatable { var meetingID: String; var records: [AnalysisRecord]; var fingerprint: String? }

    /// Встреча, для которой открыт лист.
    @Published var sheetMeetingID: String?
    @Published var service: AnalysisService {
        didSet { if service != oldValue { defaults.set(service.rawValue, forKey: Self.serviceKey) } }
    }
    @Published var templateID = PromptTemplate.summary.id
    @Published private(set) var running: Running?
    @Published private(set) var failure: Failure?
    @Published private(set) var stored: Stored?
    /// Найдена ли программа сервиса; нет значения — ещё ищем.
    @Published private(set) var installed: [AnalysisService: Bool] = [:]

    private let runner = AnalysisRunner()
    private let defaults: UserDefaults
    private var work: Task<AnalysisRecord, Error>?
    private let finished = DispatchGroup()
    private var loads = 0
    private var terminationSignal: DispatchSourceSignal?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        service = defaults.string(forKey: Self.serviceKey).flatMap(AnalysisService.init) ?? .claude
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopForExit() }
        }
        // Основное приложение при выходе шлёт окну SIGTERM: завершаемся штатно, иначе программа сервиса продолжит работать.
        // Пустой обработчик, а не SIG_IGN: игнорирование унаследовали бы запущенные программы.
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        terminationSignal = source
    }

    func open(_ meetingID: String) {
        if let running, running.meetingID == meetingID { templateID = running.templateID }
        sheetMeetingID = meetingID
    }

    func reload(_ meeting: MeetingSummary) async {
        loads += 1
        let load = loads, directory = meeting.directory
        let loaded = await Task.detached(priority: .userInitiated) {
            Stored(meetingID: meeting.id, records: AnalysisStore.load(directory),
                   fingerprint: AnalysisStore.transcriptFingerprint(directory))
        }.value
        // Более поздняя загрузка важнее: медленное чтение другой встречи не должно её затереть.
        if load == loads { stored = loaded }
    }

    func checkInstalled(_ service: AnalysisService) async {
        installed[service] = await service.isInstalled(defaults: defaults)
    }

    func start(_ meeting: MeetingSummary) {
        guard running == nil else { return }
        let template = PromptTemplate.builtin.first { $0.id == templateID } ?? .summary
        let service = service
        failure = nil
        running = Running(meetingID: meeting.id, meetingTitle: meeting.title, templateID: template.id, service: service, startedAt: Date())
        finished.enter()
        let work = Task.detached(priority: .userInitiated) { [runner, finished] in
            defer { finished.leave() }
            return try await runner.run(meeting: meeting, template: template, service: service)
        }
        self.work = work
        Task {
            var error: Error?
            do { _ = try await work.value } catch let caught { error = caught }
            if let error, !work.isCancelled {
                failure = Failure(meetingID: meeting.id, templateID: template.id, text: AnalysisError.message(error))
            } else if sheetMeetingID == meeting.id {
                await reload(meeting)
            }
            self.work = nil
            running = nil
        }
    }

    func cancel() { work?.cancel() }

    /// Окно закрывается: дожидаемся, пока программа сервиса остановится и временные файлы удалятся.
    private func stopForExit() {
        guard let work else { return }
        work.cancel()
        _ = finished.wait(timeout: .now() + 3)
    }
}
