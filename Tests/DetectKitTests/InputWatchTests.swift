import CoreAudio
import XCTest
@testable import DetectKit

/// Подменяемый HAL: ручное управление процессами, их IsRunningInput и отказами listener.
private final class FakeHAL: MicHAL {
    struct Proc { var pid: pid_t; var bundle: String; var running: Bool }
    private let lock = NSLock()
    var procs: [AudioObjectID: Proc] = [:]
    var failInputListeners = false
    var failReads = false
    var restartHandler: (() -> Void)?
    var resets = 0
    var listHandler: (() -> Void)?
    var inputHandlers: [AudioObjectID: () -> Void] = [:]
    var objectIDsCalls = 0
    var blockObjectIDs: DispatchSemaphore?
    var inputRegistrations: [AudioObjectID: Int] = [:]
    var callbackDuringRegistration = false
    var onReadInput: (() -> Void)?

    func objectIDs() throws -> [AudioObjectID] {
        if failReads { throw NSError(domain: "FakeHAL", code: 1) }
        blockObjectIDs?.wait()
        lock.lock(); defer { lock.unlock() }
        objectIDsCalls += 1
        return procs.keys.sorted()
    }
    func isRunningInput(_ o: AudioObjectID) -> Bool {
        onReadInput?()
        lock.lock(); defer { lock.unlock() }; return procs[o]?.running ?? false
    }
    func pid(_ o: AudioObjectID) -> pid_t? { lock.lock(); defer { lock.unlock() }; return procs[o]?.pid }
    func bundleID(_ o: AudioObjectID) -> String? { lock.lock(); defer { lock.unlock() }; return procs[o]?.bundle }
    func addListListener(_ h: @escaping () -> Void) -> Bool { listHandler = h; return true }
    func addInputListener(_ o: AudioObjectID, _ h: @escaping () -> Void) -> Bool {
        inputRegistrations[o, default: 0] += 1
        if callbackDuringRegistration { h() }
        if failInputListeners { return false }
        inputHandlers[o] = h
        return true
    }
    func removeInputListener(_ o: AudioObjectID) { inputHandlers[o] = nil }
    func addRestartListener(_ h: @escaping () -> Void) -> Bool { restartHandler = h; return true }
    func removeAllListeners() {
        inputHandlers.removeAll(); listHandler = nil; restartHandler = nil; resets += 1
    }

    func set(_ o: AudioObjectID, _ p: Proc?) { lock.lock(); procs[o] = p; lock.unlock() }
}

final class InputWatchTests: XCTestCase {
    // FakeHAL не должен разрешать фиктивные PID через приложения и sysctl реального Mac.
    private func makeWatch(hal: FakeHAL, now: @escaping () -> TimeInterval = { 0 },
                           runningApps: @escaping () -> [VisibleApp] = { [] },
                           parentPID: @escaping (pid_t) -> pid_t = { _ in 0 }) -> InputWatch {
        InputWatch(hal: hal, now: now,
                   resolver: .init(runningApps: runningApps, parentPID: parentPID))
    }

    func testResolverUsesInjectedApplicationsAndParents() {
        let hal = FakeHAL()
        hal.set(1, .init(pid: 200, bundle: "org.qt-project.QtWebEngineProcess", running: true))
        let telemost = VisibleApp(pid: 82764, bundleID: "ru.yandex.desktop.telemost",
                                 name: "Тестовый Телемост", ordinary: true)
        var parentReads: [pid_t] = []
        let watch = makeWatch(hal: hal, runningApps: { [telemost] }, parentPID: { pid in
            parentReads.append(pid)
            return pid == 200 ? 82764 : 1
        })
        ready(watch)
        XCTAssertEqual(watch.clients(excludingPID: -1), [MicClient(pid: 82764,
            processBundleID: "org.qt-project.QtWebEngineProcess",
            appBundleID: "ru.yandex.desktop.telemost", appName: "Тестовый Телемост")])
        XCTAssertEqual(parentReads, [200, 82764])
        XCTAssertTrue(watch.clients(excludingPID: 82764).isEmpty,
                      "свой видимый процесс исключается и при входе через helper")
    }

    func testResolverRefreshesInjectedApplicationListAfterResync() {
        let hal = FakeHAL()
        hal.set(1, .init(pid: 200, bundle: "ru.yandex.desktop.telemost", running: true))
        var time: TimeInterval = 0
        var apps: [VisibleApp] = []
        let watch = makeWatch(hal: hal, now: { time }, runningApps: { apps })
        ready(watch)
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [200])
        apps = [VisibleApp(pid: 82764, bundleID: "ru.yandex.desktop.telemost",
                           name: "Тестовый Телемост", ordinary: true)]
        time = 5
        _ = watch.clients(excludingPID: -1); watch.drain()
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [82764])
        apps = []; time = 10
        _ = watch.clients(excludingPID: -1); watch.drain()
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [200])
    }

    func testOwnProcessIsSubscribedOnlyOnceAndExcludedFromClients() {
        let hal = FakeHAL()
        hal.set(42, .init(pid: getpid(), bundle: "org.aozhiganov.callrecorder", running: true))
        let watch = makeWatch(hal: hal)
        _ = watch.clients(excludingPID: getpid())
        watch.drain()
        for _ in 0..<8 { hal.listHandler?() }
        watch.drain()
        XCTAssertEqual(hal.inputRegistrations[42], 1)
        XCTAssertNotNil(hal.inputHandlers[42])
        XCTAssertTrue(watch.clients(excludingPID: getpid()).isEmpty)
    }

    func testSynchronousHALCallbackAndSnapshotReadDoNotDeadlock() {
        let hal = FakeHAL()
        hal.callbackDuringRegistration = true
        hal.set(43, .init(pid: getpid(), bundle: "org.aozhiganov.callrecorder", running: false))
        let watch = makeWatch(hal: hal)
        let initialized = expectation(description: "Синхронный callback при регистрации не ждёт mic queue")
        _ = watch.clients(excludingPID: getpid())
        DispatchQueue.global().async { watch.drain(); initialized.fulfill() }
        guard XCTWaiter.wait(for: [initialized], timeout: 2) == .completed else {
            XCTFail("HAL registration callback blocked"); return
        }
        watch.drain() // Дождаться refresh, поставленного внутри install после первого drain.
        let refreshed = expectation(description: "Snapshot lock не удерживается во время HAL read")
        hal.onReadInput = {
            _ = watch.isReady
            _ = watch.clients(excludingPID: getpid())
            refreshed.fulfill()
        }
        hal.inputHandlers[43]?()
        guard XCTWaiter.wait(for: [refreshed], timeout: 2) == .completed else {
            XCTFail("Snapshot read inside HAL call blocked"); return
        }
        watch.drain()
        hal.onReadInput = nil
    }

    private func ready(_ watch: InputWatch) {
        _ = watch.clients(excludingPID: -1)
        watch.drain()
        XCTAssertTrue(watch.isReady)
    }

    func testFirstCallDoesNotBlockOnHALAndIsNotReady() {
        let hal = FakeHAL()
        let gate = DispatchSemaphore(value: 0)
        hal.blockObjectIDs = gate
        let watch = makeWatch(hal: hal)
        let start = CFAbsoluteTimeGetCurrent()
        let result = watch.clients(excludingPID: -1)
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 0.5, "вызов ждёт HAL")
        XCTAssertTrue(result.isEmpty)
        XCTAssertFalse(watch.isReady)
        gate.signal()
        watch.drain()
        XCTAssertTrue(watch.isReady)
    }

    func testSnapshotPicksUpHolderAndInputChange() {
        let hal = FakeHAL()
        hal.set(1, .init(pid: 501, bundle: "com.example.a", running: false))
        let watch = makeWatch(hal: hal)
        ready(watch)
        XCTAssertTrue(watch.clients(excludingPID: -1).isEmpty)
        hal.set(1, .init(pid: 501, bundle: "com.example.a", running: true))
        hal.inputHandlers[1]?()
        watch.drain()
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [501])
        XCTAssertTrue(watch.clients(excludingPID: 501).isEmpty)
        // Новый процесс появляется в списке.
        hal.set(2, .init(pid: 502, bundle: "com.example.b", running: true))
        hal.listHandler?()
        watch.drain()
        XCTAssertEqual(Set(watch.clients(excludingPID: -1).map(\.pid)), [501, 502])
    }

    /// listener не встал, процесс умер — держатель не должен остаться навсегда.
    func testDeadHolderRemovedWhenListenerFailed() {
        let hal = FakeHAL()
        hal.failInputListeners = true
        hal.set(7, .init(pid: 700, bundle: "com.example.dead", running: true))
        let watch = makeWatch(hal: hal)
        ready(watch)
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [700])
        hal.set(7, nil)
        hal.listHandler?()
        watch.drain()
        XCTAssertTrue(watch.clients(excludingPID: -1).isEmpty)
    }

    func testPollingFallbackRefreshesWithoutListeners() {
        let hal = FakeHAL()
        hal.failInputListeners = true
        hal.set(3, .init(pid: 300, bundle: "com.example.c", running: false))
        var time: TimeInterval = 0
        let watch = makeWatch(hal: hal, now: { time })
        ready(watch)
        hal.set(3, .init(pid: 300, bundle: "com.example.c", running: true))
        time = 5
        _ = watch.clients(excludingPID: -1) // ставит resync в очередь, сам не ждёт
        watch.drain()
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [300])
    }

    func testPeriodicResyncRepairsMissedListAndInputCallbacks() {
        let hal = FakeHAL()
        var time: TimeInterval = 0
        hal.set(1, .init(pid: 100, bundle: "com.example.old", running: false))
        let watch = makeWatch(hal: hal, now: { time })
        ready(watch)
        // Подписки числятся установленными, но уведомления не приходят.
        hal.set(1, .init(pid: 100, bundle: "com.example.old", running: true))
        hal.set(2, .init(pid: 200, bundle: "ru.yandex.desktop.telemost", running: true))
        for _ in 0..<1000 { _ = watch.clients(excludingPID: -1) }
        watch.drain()
        XCTAssertEqual(hal.objectIDsCalls, 1, "частые чтения не должны опрашивать HAL")
        time = 5
        _ = watch.clients(excludingPID: -1); watch.drain()
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [100, 200])
        hal.set(1, .init(pid: 100, bundle: "com.example.old", running: false))
        hal.set(2, nil)
        time = 10
        _ = watch.clients(excludingPID: -1); watch.drain()
        XCTAssertTrue(watch.clients(excludingPID: -1).isEmpty)
    }

    func testReusedObjectIDRefreshesIdentityAndSubscription() {
        let hal = FakeHAL()
        var time: TimeInterval = 0
        hal.set(1, .init(pid: 100, bundle: "com.example.old", running: true))
        let watch = makeWatch(hal: hal, now: { time })
        ready(watch)
        hal.set(1, .init(pid: 200, bundle: "ru.yandex.desktop.telemost", running: true))
        time = 5
        _ = watch.clients(excludingPID: -1); watch.drain()
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [200])
        XCTAssertEqual(hal.inputRegistrations[1], 2)
    }

    func testWakeAndServiceRestartRebuildEvenWithSameObjectIDs() {
        let hal = FakeHAL()
        hal.set(1, .init(pid: 100, bundle: "com.example.old", running: true))
        let watch = makeWatch(hal: hal)
        ready(watch)
        let obsoleteCallback = hal.restartHandler
        watch.rebuild(reason: "wake test")
        watch.drain()
        XCTAssertEqual(hal.resets, 2)
        XCTAssertEqual(hal.inputRegistrations[1], 2)
        obsoleteCallback?(); watch.drain()
        XCTAssertEqual(hal.resets, 2, "старые callback не должны оживлять старые подписки")
        hal.restartHandler?(); watch.drain()
        XCTAssertEqual(hal.resets, 3)
        XCTAssertEqual(hal.inputRegistrations[1], 3)
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [100])
    }

    func testReadFailureIsNotAnEmptySnapshotAndPollingRecovers() {
        let hal = FakeHAL()
        var time: TimeInterval = 0
        hal.set(1, .init(pid: 100, bundle: "com.example.old", running: true))
        let watch = makeWatch(hal: hal, now: { time })
        ready(watch)
        hal.failReads = true; time = 5
        _ = watch.clients(excludingPID: -1); watch.drain()
        XCTAssertFalse(watch.isReady)
        hal.failReads = false; time = 10
        _ = watch.clients(excludingPID: -1); watch.drain()
        XCTAssertTrue(watch.isReady)
        XCTAssertEqual(watch.clients(excludingPID: -1).map(\.pid), [100])
    }

    func testPeriodicRenewalRestoresSilentlyLostListeners() {
        let hal = FakeHAL()
        var time: TimeInterval = 0
        hal.set(1, .init(pid: 100, bundle: "com.example.old", running: true))
        let watch = makeWatch(hal: hal, now: { time })
        ready(watch)
        hal.inputHandlers.removeAll(); hal.listHandler = nil; hal.restartHandler = nil
        time = 60
        _ = watch.clients(excludingPID: -1); watch.drain()
        XCTAssertEqual(hal.resets, 2)
        XCTAssertNotNil(hal.listHandler)
        XCTAssertNotNil(hal.restartHandler)
        XCTAssertNotNil(hal.inputHandlers[1])
    }

    func testDetectorDoesNotCountWhileNotReady() {
        MicUsage.notReadyHits.withLock { $0 = 0 }
        var now = Date(timeIntervalSince1970: 0)
        let hal = FakeHAL()
        let gate = DispatchSemaphore(value: 0)
        hal.blockObjectIDs = gate
        hal.set(1, .init(pid: 501, bundle: "com.example.a", running: true))
        let watch = makeWatch(hal: hal)
        var starts = 0
        var config = DetectorConfig()
        config.allowedApps = ["com.example.a"]
        let detector = CallDetector(config: config, clients: {
            let r = watch.clients(excludingPID: -1)
            if !watch.isReady { MicUsage.notReadyHits.withLock { $0 += 1 } }
            return r
        }, now: { now }, hasWindows: { _ in false })
        detector.onStart = { _ in starts += 1 }
        detector.tick()
        XCTAssertFalse(detector.isReady)
        now = Date(timeIntervalSince1970: 10)
        detector.tick()
        XCTAssertEqual(starts, 0)
        gate.signal()
        watch.drain()
        detector.tick()            // первый готовый снимок: отсчёт startDelay начинается тут
        XCTAssertTrue(detector.isReady)
        XCTAssertEqual(starts, 0)
        now = Date(timeIntervalSince1970: 14)
        detector.tick()
        XCTAssertEqual(starts, 1)
    }
}
