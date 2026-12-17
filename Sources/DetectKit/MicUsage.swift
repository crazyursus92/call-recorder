import AppKit
import CoreAudio
import Darwin
import Foundation
import os

public struct MicClient: Sendable, Equatable {
    public let pid: pid_t
    public let processBundleID: String
    public let appBundleID: String
    public let appName: String

    public init(pid: pid_t, processBundleID: String, appBundleID: String, appName: String) {
        self.pid = pid
        self.processBundleID = processBundleID
        self.appBundleID = appBundleID
        self.appName = appName
    }
}

public enum MicUsage {
    /// Клиенты, у которых сейчас есть активный вход. Свой процесс отбрасывается:
    /// во время записи микрофон держит и само приложение, это не должно продлевать звонок.
    public static func activeClients(excludingPID: pid_t = getpid()) -> [MicClient] {
        let watch = InputWatch.shared
        let result = watch.clients(excludingPID: excludingPID)
        if !watch.isReady { notReadyHits.withLock { $0 += 1 } }
        return result
    }

    /// После wake/сбоя HAL: сбросить доверие к снимку и асинхронно восстановить подписки.
    public static func resynchronize() { InputWatch.shared.rebuild(reason: "wake/request") }

    /// Первичный снимок готов. Первый `activeClients` запускает его асинхронно.
    public static var isReady: Bool { InputWatch.shared.isReady }

    /// Сколько раз `activeClients` отвечал «ещё не готов»: CallDetector по приращению понимает, что пустой ответ ненастоящий.
    static let notReadyHits = OSAllocatedUnfairLock(initialState: 0)
}

// MARK: - Сведение helper → видимое приложение

struct VisibleApp {
    var pid: pid_t
    var bundleID: String
    var name: String
    /// Обычное или menu-bar приложение, не helper и не служба.
    var ordinary: Bool
}

enum AppResolver {
    /// Подменяются только источники данных; правила сведения остаются общими с приложением.
    struct Environment {
        var runningApps: () -> [VisibleApp]
        var parentPID: (pid_t) -> pid_t

        static let system = Environment(runningApps: AppResolver.runningApps,
                                        parentPID: CoreAudioProcesses.parentPID)
    }

    /// Сначала самый длинный префикс bundle id среди обычных приложений
    /// (граница — конец строки или точка), затем цепочка родительских PID.
    static func resolve(
        pid: pid_t,
        processBundleID: String,
        apps: [VisibleApp],
        parentPID: (pid_t) -> pid_t
    ) -> (pid: pid_t, bundleID: String, name: String) {
        // Zoom использует sibling bundle ID, а драйвер — обратный префикс zoom.us.
        let normalizedBundle = processBundleID.lowercased()
        if (normalizedBundle.hasPrefix("us.zoom.") && normalizedBundle != "us.zoom.xos") || normalizedBundle == "zoom.us.zoomaudiodevice" {
            if let parent = ancestor(of: pid, apps: apps, parentPID: parentPID) {
                return identity(parent, fallbackBundle: processBundleID)
            }
            let owners = apps.filter { $0.ordinary && $0.bundleID.lowercased() == "us.zoom.xos" }
            if let owner = choose(owners, pid: pid, parentPID: parentPID) {
                return identity(owner, fallbackBundle: processBundleID)
            }
        }
        if let selfApp = apps.first(where: { $0.pid == pid }),
           selfApp.ordinary,
           !HelperBundle.isHelper(processBundleID.isEmpty ? selfApp.bundleID : processBundleID) {
            return identity(selfApp, fallbackBundle: processBundleID)
        }

        if let matched = bestPrefix(of: processBundleID, in: apps, pid: pid, parentPID: parentPID) {
            return identity(matched, fallbackBundle: processBundleID)
        }

        if let ancestor = ancestor(of: pid, apps: apps, parentPID: parentPID) {
            return identity(ancestor, fallbackBundle: processBundleID)
        }

        if let selfApp = apps.first(where: { $0.pid == pid }) {
            return identity(selfApp, fallbackBundle: processBundleID)
        }
        let bundle = processBundleID
        let name = bundle.isEmpty ? "pid \(pid)" : bundle
        return (pid, bundle, name)
    }

    static func runningApps() -> [VisibleApp] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            let pid = app.processIdentifier
            guard pid > 0 else { return nil }
            let bundle = app.bundleIdentifier ?? ""
            let name = app.localizedName
                ?? app.bundleURL?.deletingPathExtension().lastPathComponent
                ?? bundle
            let ordinary: Bool
            switch app.activationPolicy {
            case .regular, .accessory:
                ordinary = !HelperBundle.isHelper(bundle)
            default:
                ordinary = false
            }
            return VisibleApp(pid: pid, bundleID: bundle, name: name, ordinary: ordinary)
        }
    }

    private static func identity(_ app: VisibleApp, fallbackBundle: String) -> (pid: pid_t, bundleID: String, name: String) {
        let bundle = app.bundleID.isEmpty ? fallbackBundle : app.bundleID
        let name = app.name.isEmpty ? (bundle.isEmpty ? "pid \(app.pid)" : bundle) : app.name
        return (app.pid, bundle, name)
    }

    /// Равный bundle id тоже подходит: content-процесс Firefox часто носит id самого Firefox.
    private static func bestPrefix(
        of processBundleID: String,
        in apps: [VisibleApp],
        pid: pid_t,
        parentPID: (pid_t) -> pid_t
    ) -> VisibleApp? {
        guard !processBundleID.isEmpty else { return nil }
        var bestLength = -1
        var candidates: [VisibleApp] = []
        for app in apps where app.ordinary && !app.bundleID.isEmpty {
            let id = app.bundleID.lowercased()
            let processBundleID = processBundleID.lowercased()
            guard processBundleID.count >= id.count, processBundleID.hasPrefix(id) else { continue }
            if processBundleID.count > id.count {
                let boundary = processBundleID.index(processBundleID.startIndex, offsetBy: id.count)
                if processBundleID[boundary] != "." { continue }
            }
            if id.count > bestLength {
                bestLength = id.count
                candidates = [app]
            } else if id.count == bestLength {
                candidates.append(app)
            }
        }
        return choose(candidates, pid: pid, parentPID: parentPID)
    }

    private static func choose(_ candidates: [VisibleApp], pid: pid_t, parentPID: (pid_t) -> pid_t) -> VisibleApp? {
        guard let first = candidates.first else { return nil }
        if candidates.count == 1 { return first }
        let ancestors = ancestorPIDs(of: pid, parentPID: parentPID)
        return candidates.first { ancestors.contains($0.pid) } ?? first
    }

    private static func ancestor(of pid: pid_t, apps: [VisibleApp], parentPID: (pid_t) -> pid_t) -> VisibleApp? {
        let chain = ancestorPIDs(of: pid, parentPID: parentPID)
        for parent in chain {
            if let app = apps.first(where: { $0.pid == parent && $0.ordinary }) {
                return app
            }
        }
        return nil
    }

    private static func ancestorPIDs(of pid: pid_t, parentPID: (pid_t) -> pid_t) -> [pid_t] {
        var chain: [pid_t] = []
        var current = pid
        for _ in 0..<16 {
            let parent = parentPID(current)
            if parent <= 1 || parent == current || chain.contains(parent) { break }
            chain.append(parent)
            current = parent
        }
        return chain
    }
}

// MARK: - Источник HAL (подменяется в тестах)

/// Минимальная поверхность Core Audio, нужная InputWatch.
protocol MicHAL: AnyObject {
    func objectIDs() throws -> [AudioObjectID]
    func isRunningInput(_ object: AudioObjectID) throws -> Bool
    func pid(_ object: AudioObjectID) -> pid_t?
    func bundleID(_ object: AudioObjectID) -> String?
    /// Слушатель смены списка процессов. false — слушатель не встал.
    func addListListener(_ handler: @escaping () -> Void) -> Bool
    /// Слушатель `IsRunningInput` процесса. false — не встал.
    func addInputListener(_ object: AudioObjectID, _ handler: @escaping () -> Void) -> Bool
    func removeInputListener(_ object: AudioObjectID)
    func addRestartListener(_ handler: @escaping () -> Void) -> Bool
    func removeAllListeners()
}

final class SystemMicHAL: MicHAL {
    private var blocks: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var systemBlocks: [AudioObjectPropertySelector: AudioObjectPropertyListenerBlock] = [:]

    deinit { removeAllListeners() }

    func objectIDs() throws -> [AudioObjectID] { try CoreAudioProcesses.objectIDs() }
    func isRunningInput(_ object: AudioObjectID) throws -> Bool { try CoreAudioProcesses.isRunningInput(object) }
    func pid(_ object: AudioObjectID) -> pid_t? { CoreAudioProcesses.pid(object) }
    func bundleID(_ object: AudioObjectID) -> String? { CoreAudioProcesses.bundleID(object) }

    private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func addSystemListener(_ selector: AudioObjectPropertySelector, _ handler: @escaping () -> Void) -> Bool {
        var property = address(selector)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &property, nil, block) == noErr else { return false }
        systemBlocks[selector] = block
        return true
    }

    func addListListener(_ handler: @escaping () -> Void) -> Bool {
        addSystemListener(kAudioHardwarePropertyProcessObjectList, handler)
    }

    func addRestartListener(_ handler: @escaping () -> Void) -> Bool {
        addSystemListener(kAudioHardwarePropertyServiceRestarted, handler)
    }

    func addInputListener(_ object: AudioObjectID, _ handler: @escaping () -> Void) -> Bool {
        var property = address(kAudioProcessPropertyIsRunningInput)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(object, &property, nil, block) == noErr else { return false }
        blocks[object] = block
        return true
    }

    func removeInputListener(_ object: AudioObjectID) {
        guard let block = blocks.removeValue(forKey: object) else { return }
        var property = address(kAudioProcessPropertyIsRunningInput)
        AudioObjectRemovePropertyListenerBlock(object, &property, nil, block)
    }

    func removeAllListeners() {
        for object in Array(blocks.keys) { removeInputListener(object) }
        for (selector, block) in systemBlocks {
            var property = address(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &property, nil, block)
        }
        systemBlocks.removeAll()
    }
}

// MARK: - Снимок занятого входа

/// Полный обход process object list — десятки синхронных вызовов HAL (~1 мс каждый).
/// Поэтому установка слушателей и первичный обход идут асинхронно на своей очереди, а
/// `clients` читает готовый снимок и никогда не ждёт HAL. До первого снимка клиентов
/// «нет», `isReady == false` (детектор в это время не начинает отсчёт).
final class InputWatch {
    static let shared = InputWatch(hal: SystemMicHAL())

    struct Holder: Equatable {
        var object: AudioObjectID
        var pid: pid_t
        var bundle: String
    }

    private struct Snapshot {
        var holders: [Holder] = []
        var generation = 0
        var built: [MicClient] = []
        var builtGeneration = -1
        var builtExcluding: pid_t = -1
        var logged: [MicClient]? = nil
    }

    private struct Gate {
        var started = false
        var ready = false
        var resyncQueued = false
        var rebuildReason: String? = nil
        var nextRefresh: TimeInterval = 0
        var lastSuccess: TimeInterval = -.infinity
        var listenerEpoch = 0
    }

    private let hal: MicHAL
    private let resolver: AppResolver.Environment
    private let now: () -> TimeInterval
    private let refreshInterval: TimeInterval
    private let queue = DispatchQueue(label: "org.aozhiganov.callrecorder.detect.mic", qos: .utility, autoreleaseFrequency: .workItem)
    private let snapshot = OSAllocatedUnfairLock(initialState: Snapshot())
    private let gate = OSAllocatedUnfairLock(initialState: Gate())
    // Только queue. PID позволяет заметить повторное использование AudioObjectID.
    private var listening: [AudioObjectID: pid_t] = [:]
    private var epoch = 0
    private var lastRebuild: TimeInterval = -.infinity
    private var lastError: String?
    private var lastObjects: [AudioObjectID] = []

    init(hal: MicHAL, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         refreshInterval: TimeInterval = 5, resolver: AppResolver.Environment = .system) {
        self.hal = hal
        self.resolver = resolver
        self.now = now
        self.refreshInterval = refreshInterval
    }

    var isReady: Bool { gate.withLock { $0.ready } }
    var isStarted: Bool { gate.withLock { $0.started } }
    func drain() { queue.sync {} }

    func rebuild(reason: String) { request(force: true, rebuildReason: reason) }

    // HAL никогда не вызывается под snapshot/gate lock или на вызывающем потоке.
    private func request(force: Bool = false, rebuildReason: String? = nil) {
        let moment = now()
        let enqueue = gate.withLock { state -> Bool in
            if !state.started { state.started = true; state.rebuildReason = "initial" }
            if let rebuildReason { state.rebuildReason = rebuildReason }
            if state.rebuildReason != nil || moment - state.lastSuccess > 3 * refreshInterval { state.ready = false }
            guard !state.resyncQueued, force || state.rebuildReason != nil || moment >= state.nextRefresh else { return false }
            state.resyncQueued = true
            return true
        }
        guard enqueue else { return }
        queue.async { [self] in
            let reason = gate.withLock { state -> String? in
                let reason = state.rebuildReason
                state.rebuildReason = nil
                return reason
            }
            // Подписки могли исчезнуть без уведомления о рестарте. Раз в минуту обновляем их.
            if let reason { install(reason: reason) }
            else if now() - lastRebuild >= 60 { install(reason: "periodic listener renewal") }
            let success = resync()
            let again = gate.withLock { state -> Bool in
                state.ready = success && state.rebuildReason == nil
                if success { state.lastSuccess = now() }
                state.nextRefresh = now() + refreshInterval
                state.resyncQueued = false
                return state.rebuildReason != nil
            }
            if again { request(force: true) }
        }
    }

    func clients(excludingPID: pid_t) -> [MicClient] {
        request()
        guard isReady else { return [] }
        if let cached = snapshot.withLock({ state -> [MicClient]? in
            guard state.generation == state.builtGeneration, state.builtExcluding == excludingPID else { return nil }
            return state.built
        }) { return cached }
        let (raw, generation) = snapshot.withLock { ($0.holders, $0.generation) }
        let built = Self.resolve(raw, excludingPID: excludingPID, environment: resolver)
        let changed = snapshot.withLock { state -> Bool in
            guard state.generation == generation else { return false }
            state.built = built; state.builtGeneration = generation; state.builtExcluding = excludingPID
            let changed = state.logged != built
            state.logged = built
            return changed
        }
        if changed { DetectLog.info("clients: " + DetectLog.describe(built)) }
        return built
    }

    private func callback(restart: Bool = false) -> () -> Void {
        let installedEpoch = epoch
        return { [weak self] in
            guard let self else { return }
            guard self.gate.withLock({ $0.listenerEpoch == installedEpoch }) else { return }
            self.request(force: true, rebuildReason: restart ? "coreaudiod restarted" : nil)
        }
    }

    private func install(reason: String) {
        epoch += 1
        gate.withLock { $0.listenerEpoch = epoch }
        hal.removeAllListeners()
        listening.removeAll()
        let list = hal.addListListener(callback())
        let restart = hal.addRestartListener(callback(restart: true))
        lastRebuild = now()
        DetectLog.info("resync/rebuild: \(reason); listListener=\(list), restartListener=\(restart)")
    }

    private func resync() -> Bool {
        do {
            let ids = try hal.objectIDs().sorted()
            var holders: [Holder] = []
            var identities: [AudioObjectID: pid_t] = [:]
            for id in ids {
                guard let pid = hal.pid(id) else {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadObjectError))
                }
                guard pid > 0 else { continue }
                identities[id] = pid
                if try hal.isRunningInput(id) {
                    holders.append(Holder(object: id, pid: pid, bundle: hal.bundleID(id) ?? ""))
                }
            }
            for (id, pid) in listening where identities[id] != pid {
                hal.removeInputListener(id)
                listening[id] = nil
            }
            for (id, pid) in identities where listening[id] == nil {
                if hal.addInputListener(id, callback()) { listening[id] = pid }
            }
            let currentHolders = holders
            let changed = snapshot.withLock { state -> Bool in
                let changed = state.holders != currentHolders
                state.holders = currentHolders
                // Переоцениваем и сведения о родителе: приложение могло появиться позже helper.
                state.generation += 1
                return changed
            }
            if changed || ids != lastObjects || lastError != nil {
                DetectLog.info("resync: objects=\(ids.count), holders=\(holders.count), listeners=\(listening.count), recovered=\(lastError != nil)")
            }
            lastObjects = ids
            lastError = nil
            return true
        } catch {
            let message = error.localizedDescription
            if lastError != message { DetectLog.info("resync failed (snapshot not ready): \(message)") }
            lastError = message
            return false
        }
    }

    private static func resolve(_ raw: [Holder], excludingPID: pid_t,
                                environment: AppResolver.Environment) -> [MicClient] {
        let holders = raw.filter { $0.pid != excludingPID && $0.pid > 0 }
        if holders.isEmpty { return [] }
        let apps = environment.runningApps()
        var result: [MicClient] = []
        result.reserveCapacity(holders.count)
        for holder in holders {
            let resolved = AppResolver.resolve(
                pid: holder.pid,
                processBundleID: holder.bundle,
                apps: apps,
                parentPID: environment.parentPID
            )
            if resolved.pid == excludingPID || holder.pid == excludingPID { continue }
            let appBundle = resolved.bundleID.isEmpty ? holder.bundle : resolved.bundleID
            let name = resolved.name.isEmpty
                ? (appBundle.isEmpty ? "Неизвестное приложение" : appBundle)
                : resolved.name
            result.append(MicClient(
                pid: resolved.pid,
                processBundleID: holder.bundle,
                appBundleID: appBundle,
                appName: name
            ))
        }
        return result
    }
}

enum HelperBundle {
    static func isHelper(_ bundleID: String) -> Bool {
        if bundleID.isEmpty { return false }
        if bundleID.contains(".helper") || bundleID.contains(".Helper") { return true }
        if bundleID.hasPrefix("com.apple.WebKit.") || bundleID.hasPrefix("com.apple.webkit.") { return true }
        if bundleID.contains("plugincontainer") || bundleID.contains("PluginContainer") { return true }
        if bundleID.hasSuffix(".WebContent") || bundleID.hasSuffix(".webcontent") { return true }
        return false
    }
}

// MARK: - Core Audio process objects

private enum CoreAudioProcesses {
    private static let globalScope = kAudioObjectPropertyScopeGlobal
    private static let mainElement = kAudioObjectPropertyElementMain

    static func objectIDs() throws -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: globalScope,
            mElement: mainElement
        )
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        let sizeStatus = AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
        guard sizeStatus == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(sizeStatus)) }
        guard size <= 1_048_576, size % UInt32(MemoryLayout<AudioObjectID>.stride) == 0 else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadPropertySizeError))
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.stride
        guard count > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: count)
        let status = ids.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kAudioHardwareBadPropertySizeError }
            return AudioObjectGetPropertyData(system, &address, 0, nil, &size, base)
        }
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        let actual = min(count, Int(size) / MemoryLayout<AudioObjectID>.stride)
        if actual < ids.count { ids.removeSubrange(actual..<ids.count) }
        return ids
    }

    static func isRunningInput(_ object: AudioObjectID) throws -> Bool {
        guard let value = readUInt32(object, kAudioProcessPropertyIsRunningInput) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadObjectError))
        }
        return value != 0
    }

    static func pid(_ object: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: globalScope,
            mElement: mainElement
        )
        var value: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    /// Core Audio отдаёт CFString с +1. Забираем владение, чтобы опрос раз в секунду не тёк.
    static func bundleID(_ object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: globalScope,
            mElement: mainElement
        )
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanaged) { pointer -> OSStatus in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, UnsafeMutableRawPointer(pointer))
        }
        guard status == noErr, let unmanaged else { return nil }
        return unmanaged.takeRetainedValue() as String
    }

    static func parentPID(_ pid: pid_t) -> pid_t {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        let rc = mib.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return sysctl(base, u_int(buffer.count), &info, &size, nil, 0)
        }
        guard rc == 0, size >= MemoryLayout<kinfo_proc>.stride else { return 0 }
        return info.kp_eproc.e_ppid
    }

    private static func readUInt32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: globalScope,
            mElement: mainElement
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}
