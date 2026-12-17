import Foundation
import ProcessingLock

// Автообновление (docs/UPDATES.md). Здесь только состояния и порядок действий; сеть, проверки и замена — в UpdateKit.

/// Найденная новая версия.
struct UpdateRelease: Equatable, Sendable {
    var version: String
    var build: Int
    var notes: String
}

/// Скачанная и проверенная версия; `launch` запускает помощника замены.
struct PreparedRelease: Sendable {
    var build: Int
    var losesPermissions: Bool
    var launch: @Sendable () throws -> Void
}

/// В тестах подменяется заглушкой: сети в них нет.
@MainActor
protocol UpdateSource: AnyObject {
    func check() async throws -> UpdateRelease?
    func prepare(_ release: UpdateRelease, progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedRelease
}

/// Снимок для меню и окна настроек. В userInfo только plist-типы.
struct UpdateStatus: Equatable {
    enum Phase: String {
        case disabled, idle, checking, upToDate, available, downloading, waitingRecording, installing, failed
    }

    var phase: Phase = .idle
    var version = ""
    var build = 0
    var newVersion: String?
    var notes = ""
    var percent = 0
    var lastCheck: Date?
    var error: String?
    var losesPermissions = false

    /// Идёт проверка или установка: новые команды не принимаются.
    var isBusy: Bool { [.checking, .downloading, .waitingRecording, .installing].contains(phase) }
    var canInstall: Bool { newVersion != nil && (phase == .available || phase == .failed) }

    /// nil — пункт меню скрыт.
    var menuTitle: String? {
        switch phase {
        case .disabled: return nil
        case .downloading: return "Обновление: качаю \(percent) %"
        case .waitingRecording: return "Обновление ждёт окончания записи…"
        case .installing: return "Обновление: ставлю…"
        default: return canInstall ? "Обновить до \(newVersion ?? "")…" : "Проверить обновления…"
        }
    }

    var text: String {
        switch phase {
        case .disabled: return "Обновления в этой сборке не настроены."
        case .idle: return ""
        case .checking: return "Проверяю…"
        case .upToDate: return "У вас свежая версия."
        case .available: return "Есть версия \(newVersion ?? "")."
        case .downloading: return "Качаю версию \(newVersion ?? ""): \(percent) %"
        case .waitingRecording: return "Версия \(newVersion ?? "") скачана. Жду окончания записи."
        case .installing: return "Ставлю обновление. Приложение сейчас перезапустится."
        case .failed: return "Не получилось."
        }
    }

    func dictionary() -> [String: Any] {
        var d: [String: Any] = ["phase": phase.rawValue, "version": version, "build": build, "notes": notes,
                                "percent": percent, "losesPermissions": losesPermissions]
        if let newVersion { d["newVersion"] = newVersion }
        if let lastCheck { d["lastCheck"] = lastCheck.timeIntervalSince1970 }
        if let error { d["error"] = error }
        return d
    }

    init(phase: Phase = .idle, version: String = "", build: Int = 0) {
        self.phase = phase; self.version = version; self.build = build
    }

    init?(dictionary d: [AnyHashable: Any]?) {
        guard let d, let raw = d["phase"] as? String, let phase = Phase(rawValue: raw) else { return nil }
        self.phase = phase
        version = d["version"] as? String ?? ""
        build = d["build"] as? Int ?? 0
        newVersion = d["newVersion"] as? String
        notes = d["notes"] as? String ?? ""
        percent = d["percent"] as? Int ?? 0
        lastCheck = (d["lastCheck"] as? Double).map(Date.init(timeIntervalSince1970:))
        error = d["error"] as? String
        losesPermissions = d["losesPermissions"] as? Bool ?? false
    }
}

@MainActor
final class UpdateController {
    static let interval: TimeInterval = 24 * 3600
    /// После запуска не лезем в сеть сразу: сначала восстановление записей.
    static let startDelay: TimeInterval = 60

    /// Что нужно от приложения.
    struct Host {
        /// Идёт запись, её сохранение, восстановление или перенос.
        var isBusy: () -> Bool
        var modelDownloading: () -> Bool
        /// «Загрузка модели прервётся. Обновить?» Ответ приходит замыканием: вопрос не должен держать главную очередь.
        var confirmInterrupt: (_ answer: @escaping @MainActor (Bool) -> Void) -> Void
        /// Обычный путь выхода: запускает помощника и завершает приложение, только если записи нет.
        var exit: (_ launch: () throws -> Void) -> Bool
    }

    private let source: UpdateSource?
    private let host: Host
    private let preferences: AppPreferences
    private let temporarySignature: Bool
    private let now: () -> Date
    private var release: UpdateRelease?
    private var prepared: PreparedRelease?
    private var asking = false
    private var timer: Timer?
    private(set) var task: Task<Void, Never>?
    private(set) var status: UpdateStatus { didSet { if status != oldValue { onChange?(status) } } }
    var onChange: ((UpdateStatus) -> Void)?

    /// `source == nil` — обновления в сборке не настроены: в сеть не ходим.
    init(source: UpdateSource?, version: String, build: Int, temporarySignature: Bool,
         preferences: AppPreferences, host: Host, now: @escaping () -> Date = Date.init) {
        self.source = source
        self.host = host
        self.preferences = preferences
        self.temporarySignature = temporarySignature
        self.now = now
        var status = UpdateStatus(phase: source == nil ? .disabled : .idle, version: version, build: build)
        status.losesPermissions = source != nil && temporarySignature
        if let last = preferences.object(forKey: Keys.updateLastCheck) as? Double {
            status.lastCheck = Date(timeIntervalSince1970: last)
        }
        self.status = status
    }

    deinit { timer?.invalidate() }

    var automatic: Bool { preferences.object(forKey: Keys.updateAuto) as? Bool ?? true }

    /// Сколько ждать до автоматической проверки. Переведённые назад часы не откладывают её дольше суток.
    static func delay(lastCheck: Date?, now: Date) -> TimeInterval {
        guard let lastCheck else { return startDelay }
        return min(interval, max(startDelay, lastCheck.addingTimeInterval(interval).timeIntervalSince(now)))
    }

    /// Один разовый таймер: после долгого сна он сработает один раз, а не пачкой.
    func schedule() {
        timer?.invalidate()
        timer = nil
        guard source != nil, automatic else { return }
        let delay = Self.delay(lastCheck: status.lastCheck, now: now())
        let t = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.automaticCheck() }
        }
        t.tolerance = min(3600, delay / 10)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var scheduledAt: Date? { timer?.fireDate }

    func automaticCheck() {
        check()
        if task == nil || status.phase != .checking { schedule() }
    }

    func check() {
        guard let source, !status.isBusy else { return }
        status.phase = .checking
        status.error = nil
        task = Task { @MainActor [weak self] in
            do {
                let found = try await source.check()
                self?.checked(.success(found))
            } catch {
                self?.checked(.failure(error))
            }
        }
    }

    private func checked(_ result: Result<UpdateRelease?, Error>) {
        let date = now()
        preferences.set(date.timeIntervalSince1970, forKey: Keys.updateLastCheck)
        var next = status
        next.lastCheck = date
        switch result {
        case .success(let found):
            release = found
            if prepared?.build != found?.build { prepared = nil }
            next.phase = found == nil ? .upToDate : .available
            next.newVersion = found?.version
            next.notes = found?.notes ?? ""
            next.losesPermissions = temporarySignature || prepared?.losesPermissions == true
        case .failure(let error):
            next.phase = .failed
            next.error = error.localizedDescription
        }
        status = next
        schedule()
    }

    /// Нажали «Обновить».
    func install() {
        guard let source, let release, status.canInstall else { return }
        status.error = nil
        if prepared != nil { proceed(); return }
        status.percent = 0
        status.phase = .downloading
        task = Task { @MainActor [weak self] in
            do {
                let ready = try await source.prepare(release) { [weak self] fraction in
                    Task { @MainActor [weak self] in self?.progress(fraction) }
                }
                guard let self else { return }
                self.prepared = ready
                self.status.losesPermissions = self.temporarySignature || ready.losesPermissions
                self.proceed()
            } catch {
                self?.fail(error)
            }
        }
    }

    private func progress(_ fraction: Double) {
        guard status.phase == .downloading, fraction.isFinite else { return }
        status.percent = max(status.percent, Int((min(1, max(0, fraction)) * 100).rounded(.down)))
    }

    private func fail(_ error: Error) {
        prepared = nil   // при повторе скачиваем и проверяем заново
        status.error = error.localizedDescription
        status.phase = .failed
    }

    /// Запись закончилась или освободилась: продолжаем отложенную установку.
    func recordingStateChanged() {
        if status.phase == .waitingRecording { proceed() }
    }

    private func proceed() {
        guard prepared != nil, !asking else { return }
        if host.isBusy() { status.phase = .waitingRecording; return }
        guard host.modelDownloading() else { leave(); return }
        asking = true
        host.confirmInterrupt { [weak self] go in
            guard let self else { return }
            self.asking = false
            if go { self.leave() } else { self.status.phase = .available }
        }
    }

    private func leave() {
        guard let prepared else { return }
        // Пока висел вопрос, могла начаться запись.
        if host.isBusy() { status.phase = .waitingRecording; return }
        status.phase = .installing
        var failure: Error?
        let left = host.exit {
            do { try prepared.launch() }
            catch { failure = error; throw error }
        }
        if left { return }
        if let failure { fail(failure) } else { status.phase = .waitingRecording }
    }

    /// Загрузка модели идёт в отдельном процессе и держит `.install.lock` в папке модели.
    nonisolated static func modelDownloading(root: URL) -> Bool {
        let models = root.appendingPathComponent("models", isDirectory: true)
        let fm = FileManager.default
        func children(_ folder: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        }
        return children(models).flatMap(children).contains { folder in
            guard fm.fileExists(atPath: folder.appendingPathComponent(".install.lock").path) else { return false }
            do { _ = try RecordingProcessingLock(directory: folder, name: ".install.lock"); return false }
            catch RecordingProcessingLock.Failure.busy { return true }
            catch { return false }
        }
    }
}
