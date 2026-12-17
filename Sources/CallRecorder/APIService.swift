import Foundation
import os
import APIKit

/// Сервер и его файлы: в тестах подменяются.
protocol APIServing: AnyObject {
    func start() async throws -> UInt16
    func stop()
}
extension APIServer: APIServing {}

protocol APIFileStore {
    func loadOrCreateToken() throws -> String
    func writeEndpoint(port: UInt16, pid: Int32) throws
    func removeEndpoint(pid: Int32)
}
extension APIFiles: APIFileStore {}

extension Notification.Name {
    /// Основной процесс → окно настроек: чем закончилось включение API (userInfo: error).
    static let apiState = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.api.state")
}

/// Включает и выключает API по настройкам apiEnabled/apiPort.
@MainActor
final class APIService {
    typealias ServerFactory = (_ port: UInt16, _ token: String, _ control: RecorderControl) -> APIServing

    private let control: RecorderControl
    private let files: APIFileStore
    private let prefs: AppPreferences
    private let makeServer: ServerFactory
    private let report: (String?) -> Void
    private let pid = ProcessInfo.processInfo.processIdentifier
    private var server: APIServing?
    /// Порт из настроек, для которого запущен (или запускается) сервер; nil — API выключен.
    private var requested: Int?
    private var generation = 0
    private(set) var error: String?
    private(set) var startTask: Task<Void, Never>?

    init(control: RecorderControl, files: APIFileStore = APIFiles(root: AppSettings.dataRoot),
         preferences: AppPreferences = AppSettings.defaults,
         makeServer: @escaping ServerFactory = { port, token, control in
             let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "api")
             return APIServer(port: port, token: token, control: control) { log.notice("\($0, privacy: .private)") }
         },
         report: @escaping (String?) -> Void = { APIService.publish($0) }) {
        self.control = control
        self.files = files
        prefs = preferences
        self.makeServer = makeServer
        self.report = report
    }

    /// Текст ошибки остаётся в настройках (для следующего открытия окна) и уходит открытому окну.
    nonisolated static func publish(_ error: String?) {
        AppSettings.defaults.set(error ?? "", forKey: Keys.apiError)
        AppSettings.defaults.synchronize()
        DistributedNotificationCenter.default().postNotificationName(
            .apiState, object: nil, userInfo: ["error": error ?? ""], deliverImmediately: true)
    }

    /// Вызывается при запуске и после смены настроек. После ошибки следующий вызов пробует снова.
    func apply() {
        prefs.synchronize()
        let wanted = prefs.bool(forKey: Keys.apiEnabled) ? prefs.integer(forKey: Keys.apiPort) : nil
        if wanted == requested, error == nil { return }
        stop()
        requested = wanted
        finish(nil)
        guard let wanted else { return }
        guard let port = UInt16(exactly: wanted), port > 0 else { return finish("Неверный порт API: \(wanted).") }
        let current = generation
        startTask = Task { @MainActor [weak self] in await self?.start(port: port, generation: current) }
    }

    private func start(port: UInt16, generation current: Int) async {
        guard current == generation else { return }
        do {
            let new = makeServer(port, try files.loadOrCreateToken(), control)
            server = new
            let actual = try await new.start()
            // Пока запускались, API выключили или сменили порт.
            guard current == generation else { return new.stop() }
            try files.writeEndpoint(port: actual, pid: pid)
        } catch {
            guard current == generation else { return }
            server?.stop()
            server = nil
            finish("Не удалось включить API на порту \(port): \(PublicStatusFormat.sanitize(error.localizedDescription) ?? "ошибка")")
        }
    }

    private func finish(_ text: String?) {
        error = text
        report(text)
    }

    /// Выключение и выход: сервер останавливается, endpoint.json удаляется.
    func stop() {
        generation += 1
        requested = nil
        server?.stop()
        server = nil
        files.removeEndpoint(pid: pid)
    }
}
