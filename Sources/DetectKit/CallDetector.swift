import Foundation

public struct DetectorConfig: Sendable, Equatable {
    public static let defaultAllowedApps = ["ru.yandex.desktop.telemost", "us.zoom.xos"]
    /// Точные bundle ID приложений-владельцев после сведения helper, без учёта регистра.
    public var allowedApps: [String] = Self.defaultAllowedApps
    public var startDelay: TimeInterval = 4
    public var stopDelay: TimeInterval = 45
    public var pollInterval: TimeInterval = 1
    /// Префикс bundle id или точное имя приложения. Пустые строки игнорируются.
    public var exclusions: [String] = []

    public init() {}

    public func allows(_ client: MicClient) -> Bool {
        let owner = client.appBundleID.lowercased()
        return !owner.isEmpty && allowedApps.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == owner
        }
    }
}

public final class CallDetector {
    public var onStart: ((MicClient) -> Void)?
    public var onStop: (() -> Void)?
    public private(set) var isCallActive = false

    private var config: DetectorConfig
    private let clients: () -> [MicClient]
    private let now: () -> Date
    private let hasWindows: (pid_t) -> Bool
    private var timer: Timer?
    private struct ClientID: Hashable {
        let pid: pid_t
        let bundle: String
        init(_ client: MicClient) { pid = client.pid; bundle = client.appBundleID.lowercased() }
    }
    private struct Presence {
        var lastWindow: Date
        var checkedWindow: Date
        var hasWindow: Bool
        var background = false
    }
    private var busySince: [ClientID: Date] = [:]
    private var suppressed: [ClientID: Date] = [:]
    private var presence: [ClientID: Presence] = [:]
    private var lastClients: [MicClient] = []
    private var ignoredClients = Set<ClientID>()
    private let log: (String) -> Void
    private let suppressionTimeout: TimeInterval
    private let backgroundTimeout: TimeInterval
    private var idleSince: Date?
    /// Последний опрос ответил «снимок ещё не готов».
    private var lastTickNotReady = false

    public convenience init(
        config: DetectorConfig,
        clients: @escaping () -> [MicClient] = { MicUsage.activeClients() },
        now: @escaping () -> Date = Date.init
    ) {
        self.init(config: config, clients: clients, now: now, hasWindows: WindowInfo.processHasOnScreenWindow)
    }

    init(
        config: DetectorConfig,
        clients: @escaping () -> [MicClient],
        now: @escaping () -> Date,
        hasWindows: @escaping (pid_t) -> Bool,
        suppressionTimeout: TimeInterval = 30 * 60,
        backgroundTimeout: TimeInterval = 4 * 60 * 60,
        log: @escaping (String) -> Void = DetectLog.info
    ) {
        self.config = config
        self.clients = clients
        self.now = now
        self.hasWindows = hasWindows
        self.suppressionTimeout = suppressionTimeout
        self.backgroundTimeout = backgroundTimeout
        self.log = log
    }

    /// Повторяющийся таймер на main с шагом `pollInterval`. Первый опрос — сразу.
    public func start() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.start() }
            return
        }
        guard timer == nil else { return }
        scheduleTimer()
        tick()
    }

    public func stop() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.stop() }
            return
        }
        timer?.invalidate()
        timer = nil
    }

    public func update(config: DetectorConfig) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.update(config: config) }
            return
        }
        let intervalChanged = config.pollInterval != self.config.pollInterval
        self.config = config
        guard intervalChanged, timer != nil else { return }
        timer?.invalidate()
        timer = nil
        scheduleTimer()
    }

    /// Первичный снимок MicUsage готов. Для подменённого `clients` всегда true.
    public var isReady: Bool {
        !lastTickNotReady
    }

    /// Забыть состояние без колбэков: после wake отсчёт startDelay начинается заново.
    public func reset() {
        DetectLog.info("reset detector")
        isCallActive = false
        busySince.removeAll()
        idleSince = nil
        suppressed.removeAll()
        presence.removeAll()
        lastClients.removeAll()
        ignoredClients.removeAll()
        lastTickNotReady = false
    }

    /// Подавляем только приложения текущего снимка, до освобождения входа или таймаута.
    public func suppressUntilMicReleased() {
        let hits = MicUsage.notReadyHits.withLock { $0 }
        let current = clients()
        let list = MicUsage.notReadyHits.withLock { $0 } == hits ? current : lastClients
        let expiry = now().addingTimeInterval(suppressionTimeout)
        let targets = list.filter { config.allows($0) && !Self.isExcluded($0, config.exclusions) }
        for client in targets {
            suppressed[ClientID(client)] = expiry
        }
        DetectLog.info("suppress for \(suppressionTimeout)s: " + DetectLog.describe(targets))
        busySince.removeAll()
        idleSince = nil
        isCallActive = false
    }

    public func tick() {
        let moment = now()
        let hitsBefore = MicUsage.notReadyHits.withLock { $0 }
        let list = clients()
        lastTickNotReady = MicUsage.notReadyHits.withLock { $0 } != hitsBefore
        if lastTickNotReady {
            // Не засчитываем неизвестный интервал как непрерывное занятие или освобождение.
            busySince.removeAll()
            idleSince = nil
            return
        }
        lastClients = list
        let active = Set(list.map(ClientID.init))
        ignoredClients.formIntersection(active)
        presence = presence.filter { active.contains($0.key) }
        for (id, expiry) in suppressed where !active.contains(id) || moment >= expiry {
            suppressed[id] = nil
            DetectLog.info("suppress released/expired: \(id.bundle) pid=\(id.pid)")
        }

        var seen = Set<ClientID>()
        let eligible = list.filter { client in
            let id = ClientID(client)
            guard seen.insert(id).inserted else { return false }
            guard config.allows(client) else {
                if ignoredClients.insert(id).inserted {
                    log("ignored (not allowed): " + DetectLog.describe([client]))
                }
                return false
            }
            ignoredClients.remove(id)
            guard !Self.isExcluded(client, config.exclusions) else { return false }
            // Проверка окон редкая и только для уже известных держателей. Заголовки не читаются.
            var state = presence[id] ?? Presence(lastWindow: moment, checkedWindow: .distantPast, hasWindow: false)
            if moment.timeIntervalSince(state.checkedWindow) >= 60 {
                state.hasWindow = hasWindows(client.pid)
                state.checkedWindow = moment
                if state.hasWindow { state.lastWindow = moment }
            }
            let background = !state.hasWindow && moment.timeIntervalSince(state.lastWindow) >= backgroundTimeout
            if background != state.background {
                DetectLog.info("background holder \(background ? "ignored" : "returned"): \(client.appBundleID) pid=\(client.pid)")
            }
            state.background = background
            presence[id] = state
            return suppressed[id] == nil && !background
        }

        if isCallActive {
            if eligible.isEmpty {
                if idleSince == nil { idleSince = moment; DetectLog.info("idle: waiting stopDelay") }
                if let idleSince, moment.timeIntervalSince(idleSince) >= config.stopDelay {
                    self.idleSince = nil
                    isCallActive = false
                    DetectLog.info("idle -> stop")
                    onStop?()
                }
            } else {
                if idleSince != nil { DetectLog.info("idle -> busy (stop cancelled)") }
                idleSince = nil
            }
            return
        }

        let eligibleIDs = Set(eligible.map(ClientID.init))
        busySince = busySince.filter { eligibleIDs.contains($0.key) }
        for client in eligible where busySince[ClientID(client)] == nil {
            busySince[ClientID(client)] = moment
            DetectLog.info("busy: waiting startDelay: \(client.appBundleID) pid=\(client.pid)")
        }
        let ready = eligible.filter { moment.timeIntervalSince(busySince[ClientID($0)]!) >= config.startDelay }
        guard let best = preferred(ready) else { return }
        busySince.removeAll()
        idleSince = nil
        isCallActive = true
        DetectLog.info("busy -> start: " + DetectLog.describe([best]))
        onStart?(best)
    }

    private func scheduleTimer() {
        let interval = config.pollInterval > 0 ? config.pollInterval : 1
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Среди неисключённых — первый, у кого есть окна; иначе просто первый.
    private func preferred(_ list: [MicClient]) -> MicClient? {
        guard let first = list.first else { return nil }
        if list.count == 1 || presence[ClientID(first)]?.hasWindow == true { return first }
        for client in list.dropFirst() where presence[ClientID(client)]?.hasWindow == true {
            return client
        }
        return first
    }

    static func isExcluded(_ client: MicClient, _ exclusions: [String]) -> Bool {
        for raw in exclusions {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty { continue }
            if client.appName == token { return true }
            if client.appBundleID.hasPrefix(token) || client.processBundleID.hasPrefix(token) {
                return true
            }
        }
        return false
    }
}
