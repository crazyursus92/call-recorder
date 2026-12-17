import Darwin
import XCTest
@testable import DetectKit

final class CallDetectorTests: XCTestCase {
    private func client(
        _ name: String,
        bundle: String,
        process: String? = nil,
        pid: pid_t = 100
    ) -> MicClient {
        MicClient(
            pid: pid,
            processBundleID: process ?? bundle,
            appBundleID: bundle,
            appName: name
        )
    }

    private func make(
        start: TimeInterval = 4,
        stop: TimeInterval = 45,
        exclusions: [String] = [],
        now: @escaping () -> Date,
        clients: @escaping () -> [MicClient],
        hasWindows: @escaping (pid_t) -> Bool = { _ in false }
    ) -> CallDetector {
        var config = DetectorConfig()
        // Эти тесты проверяют автомат состояний; список разрешений задаётся явно для фикстур.
        config.allowedApps = ["us.zoom.xos", "ru.yandex.desktop.telemost", "ru.keepcoder.Telegram",
            "com.google.Chrome", "com.google.Chrome.helper", "com.apple.VoiceMemos", "org.mozilla.nightly",
            "company.thebrowser.Browser", "app.a", "app.b"]
        config.startDelay = start
        config.stopDelay = stop
        config.exclusions = exclusions
        return CallDetector(config: config, clients: clients, now: now, hasWindows: hasWindows)
    }

    func testDefaultsMatchContract() {
        let config = DetectorConfig()
        XCTAssertEqual(config.startDelay, 4)
        XCTAssertEqual(config.stopDelay, 45)
        XCTAssertEqual(config.pollInterval, 1)
        XCTAssertEqual(config.exclusions, [])
        XCTAssertEqual(config.allowedApps, ["ru.yandex.desktop.telemost", "us.zoom.xos"])
    }

    func testStartsExactlyAfterContinuousDelay() {
        var now = Date(timeIntervalSince1970: 1_000)
        let zoom = client("zoom.us", bundle: "us.zoom.xos", pid: 42)
        var starts: [MicClient] = []
        let detector = make(now: { now }, clients: { [zoom] })
        detector.onStart = { starts.append($0) }

        detector.tick()
        XCTAssertFalse(detector.isCallActive)
        XCTAssertTrue(starts.isEmpty)

        now = Date(timeIntervalSince1970: 1_003.999)
        detector.tick()
        XCTAssertFalse(detector.isCallActive)

        now = Date(timeIntervalSince1970: 1_004)
        detector.tick()
        XCTAssertTrue(detector.isCallActive)
        XCTAssertEqual(starts, [zoom])

        now = Date(timeIntervalSince1970: 1_030)
        detector.tick()
        XCTAssertEqual(starts.count, 1)
    }

    func testGapBeforeStartResetsDelay() {
        var now = Date(timeIntervalSince1970: 0)
        var holders = [client("zoom.us", bundle: "us.zoom.xos")]
        var starts = 0
        let detector = make(now: { now }, clients: { holders })
        detector.onStart = { _ in starts += 1 }

        detector.tick()
        now = Date(timeIntervalSince1970: 3.5)
        detector.tick()
        holders = []
        now = Date(timeIntervalSince1970: 3.6)
        detector.tick()
        holders = [client("zoom.us", bundle: "us.zoom.xos")]
        now = Date(timeIntervalSince1970: 3.7)
        detector.tick()
        now = Date(timeIntervalSince1970: 7.6)
        detector.tick()
        XCTAssertEqual(starts, 0)
        now = Date(timeIntervalSince1970: 7.7)
        detector.tick()
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(detector.isCallActive)
    }

    func testShortGapDoesNotStopCall() {
        var now = Date(timeIntervalSince1970: 0)
        var holders = [client("zoom.us", bundle: "us.zoom.xos")]
        var stops = 0
        let detector = make(start: 4, stop: 45, now: { now }, clients: { holders })
        detector.onStop = { stops += 1 }

        detector.tick()
        now = Date(timeIntervalSince1970: 4)
        detector.tick()
        XCTAssertTrue(detector.isCallActive)

        holders = []
        now = Date(timeIntervalSince1970: 20)
        detector.tick()
        XCTAssertEqual(stops, 0)
        XCTAssertTrue(detector.isCallActive)

        holders = [client("zoom.us", bundle: "us.zoom.xos")]
        now = Date(timeIntervalSince1970: 21)
        detector.tick()
        now = Date(timeIntervalSince1970: 400)
        detector.tick()
        XCTAssertEqual(stops, 0)
        XCTAssertTrue(detector.isCallActive)

        holders = []
        now = Date(timeIntervalSince1970: 401)
        detector.tick()
        now = Date(timeIntervalSince1970: 445.999)
        detector.tick()
        XCTAssertEqual(stops, 0)
        now = Date(timeIntervalSince1970: 446)
        detector.tick()
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(detector.isCallActive)
    }

    func testStopsExactlyAfterIdleDelay() {
        var now = Date(timeIntervalSince1970: 0)
        var holders = [client("Telegram", bundle: "ru.keepcoder.Telegram")]
        var stops = 0
        let detector = make(start: 4, stop: 45, now: { now }, clients: { holders })
        detector.onStop = { stops += 1 }

        detector.tick()
        now = Date(timeIntervalSince1970: 4)
        detector.tick()
        holders = []
        detector.tick()
        now = Date(timeIntervalSince1970: 49)
        detector.tick()
        XCTAssertEqual(stops, 1)
        now = Date(timeIntervalSince1970: 200)
        detector.tick()
        XCTAssertEqual(stops, 1)
    }

    func testExcludesByBundlePrefixAndExactName() {
        var now = Date(timeIntervalSince1970: 0)
        let zoom = client("zoom.us", bundle: "us.zoom.xos", pid: 1)
        let dictaphone = client("Диктофон", bundle: "com.apple.VoiceMemos", pid: 2)
        let meet = client(
            "Google Chrome",
            bundle: "com.google.Chrome",
            process: "com.google.Chrome.helper",
            pid: 3
        )
        var holders = [zoom, dictaphone]
        var started: MicClient?
        let detector = make(
            start: 4,
            exclusions: ["us.zoom", "Диктофон", "  "],
            now: { now },
            clients: { holders }
        )
        detector.onStart = { started = $0 }

        detector.tick()
        now = Date(timeIntervalSince1970: 30)
        detector.tick()
        XCTAssertNil(started)
        XCTAssertFalse(detector.isCallActive)

        holders = [meet]
        now = Date(timeIntervalSince1970: 31)
        detector.tick()
        now = Date(timeIntervalSince1970: 35)
        detector.tick()
        XCTAssertEqual(started, meet)
    }

    func testNameExclusionIsExact() {
        let now = Date(timeIntervalSince1970: 0)
        let nightly = client("Firefox Nightly", bundle: "org.mozilla.nightly", pid: 7)
        var started = false
        let detector = make(
            start: 0,
            exclusions: ["Firefox"],
            now: { now },
            clients: { [nightly] }
        )
        detector.onStart = { _ in started = true }
        detector.tick()
        XCTAssertTrue(started)
    }

    func testSuppressUntilMicReleased() {
        var now = Date(timeIntervalSince1970: 0)
        var holders = [client("zoom.us", bundle: "us.zoom.xos", pid: 9)]
        var starts = 0
        let detector = make(start: 4, stop: 45, now: { now }, clients: { holders })
        detector.onStart = { _ in starts += 1 }
        var stops = 0
        detector.onStop = { stops += 1 }

        detector.tick()
        now = Date(timeIntervalSince1970: 4)
        detector.tick()
        XCTAssertEqual(starts, 1)
        detector.suppressUntilMicReleased()
        XCTAssertFalse(detector.isCallActive)

        now = Date(timeIntervalSince1970: 500)
        detector.tick()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(stops, 0)

        holders = []
        now = Date(timeIntervalSince1970: 501)
        detector.tick()
        holders = [client("zoom.us", bundle: "us.zoom.xos", pid: 9)]
        now = Date(timeIntervalSince1970: 502)
        detector.tick()
        now = Date(timeIntervalSince1970: 505.999)
        detector.tick()
        XCTAssertEqual(starts, 1)
        now = Date(timeIntervalSince1970: 506)
        detector.tick()
        XCTAssertEqual(starts, 2)
    }

    func testSuppressBeforeStartDoesNotArm() {
        var now = Date(timeIntervalSince1970: 0)
        var holders = [client("zoom.us", bundle: "us.zoom.xos")]
        var starts = 0
        let detector = make(start: 4, now: { now }, clients: { holders })
        detector.onStart = { _ in starts += 1 }
        detector.tick()
        now = Date(timeIntervalSince1970: 2)
        detector.suppressUntilMicReleased()
        now = Date(timeIntervalSince1970: 100)
        detector.tick()
        XCTAssertEqual(starts, 0)

        holders = []
        detector.tick()
        holders = [client("zoom.us", bundle: "us.zoom.xos")]
        now = Date(timeIntervalSince1970: 101)
        detector.tick()
        now = Date(timeIntervalSince1970: 105)
        detector.tick()
        XCTAssertEqual(starts, 1)
    }

    func testUpdateConfigOnTheFly() {
        var now = Date(timeIntervalSince1970: 0)
        var holders = [client("zoom.us", bundle: "us.zoom.xos", pid: 4)]
        var config = DetectorConfig()
        config.startDelay = 10
        config.stopDelay = 45
        let detector = CallDetector(config: config, clients: { holders }, now: { now }, hasWindows: { _ in false })
        var starts = 0
        var stops = 0
        detector.onStart = { _ in starts += 1 }
        detector.onStop = { stops += 1 }

        detector.tick()
        now = Date(timeIntervalSince1970: 6)
        detector.tick()
        config.startDelay = 4
        detector.update(config: config)
        detector.tick()
        XCTAssertEqual(starts, 1, "уже набранные 6 с должны хватить на новую задержку 4 с")

        holders = []
        now = Date(timeIntervalSince1970: 7)
        detector.tick()
        config.stopDelay = 60
        detector.update(config: config)
        now = Date(timeIntervalSince1970: 50)
        detector.tick()
        XCTAssertEqual(stops, 0)
        config.stopDelay = 10
        detector.update(config: config)
        detector.tick()
        XCTAssertEqual(stops, 1)
    }

    func testUpdateExclusionsDropsIneligibleClient() {
        var now = Date(timeIntervalSince1970: 0)
        let zoom = client("zoom.us", bundle: "us.zoom.xos")
        var config = DetectorConfig()
        config.startDelay = 4
        let detector = CallDetector(config: config, clients: { [zoom] }, now: { now }, hasWindows: { _ in false })
        var starts = 0
        detector.onStart = { _ in starts += 1 }

        detector.tick()
        now = Date(timeIntervalSince1970: 3)
        config.exclusions = ["us.zoom"]
        detector.update(config: config)
        now = Date(timeIntervalSince1970: 30)
        detector.tick()
        XCTAssertEqual(starts, 0)

        config.exclusions = []
        detector.update(config: config)
        detector.tick()
        now = Date(timeIntervalSince1970: 34)
        detector.tick()
        XCTAssertEqual(starts, 1)
    }

    func testPrefersClientWithWindows() {
        let now = Date(timeIntervalSince1970: 0)
        let helper = client("Google Chrome Helper", bundle: "com.google.Chrome.helper", pid: 10)
        let chrome = client("Google Chrome", bundle: "com.google.Chrome", pid: 11)
        var started: MicClient?
        let detector = make(start: 0, now: { now }, clients: { [helper, chrome] }, hasWindows: { $0 == 11 })
        detector.onStart = { started = $0 }
        detector.tick()
        XCTAssertEqual(started, chrome)
    }

    func testFirstClientWhenNobodyHasWindows() {
        let now = Date(timeIntervalSince1970: 0)
        let first = client("zoom.us", bundle: "us.zoom.xos", pid: 1)
        let second = client("Telegram", bundle: "ru.keepcoder.Telegram", pid: 2)
        var started: MicClient?
        let detector = make(start: 0, now: { now }, clients: { [first, second] })
        detector.onStart = { started = $0 }
        detector.tick()
        XCTAssertEqual(started, first)
    }

    func testZeroDelays() {
        var now = Date(timeIntervalSince1970: 8)
        var holders = [client("zoom.us", bundle: "us.zoom.xos")]
        var starts = 0
        var stops = 0
        let detector = make(start: 0, stop: 0, now: { now }, clients: { holders })
        detector.onStart = { _ in starts += 1 }
        detector.onStop = { stops += 1 }
        detector.tick()
        XCTAssertEqual(starts, 1)
        holders = []
        now = Date(timeIntervalSince1970: 8)
        detector.tick()
        XCTAssertEqual(stops, 1)
    }

    func testResetClearsStateWithoutCallbacks() {
        var now = Date(timeIntervalSince1970: 0)
        let holders = [client("zoom.us", bundle: "us.zoom.xos")]
        var starts = 0, stops = 0
        let detector = make(start: 4, now: { now }, clients: { holders })
        detector.onStart = { _ in starts += 1 }
        detector.onStop = { stops += 1 }
        detector.tick()
        now = Date(timeIntervalSince1970: 4)
        detector.tick()
        XCTAssertTrue(detector.isCallActive)
        detector.reset()
        XCTAssertFalse(detector.isCallActive)
        XCTAssertEqual(stops, 0)
        // Микрофон всё ещё занят: старт — только через полный startDelay.
        now = Date(timeIntervalSince1970: 10)
        detector.tick()
        now = Date(timeIntervalSince1970: 13)
        detector.tick()
        XCTAssertEqual(starts, 1)
        now = Date(timeIntervalSince1970: 14)
        detector.tick()
        XCTAssertEqual(starts, 2)
    }

    func testResetClearsSuppression() {
        var now = Date(timeIntervalSince1970: 0)
        let holders = [client("zoom.us", bundle: "us.zoom.xos")]
        var starts = 0
        let detector = make(start: 4, now: { now }, clients: { holders })
        detector.onStart = { _ in starts += 1 }
        detector.suppressUntilMicReleased()
        detector.tick()
        detector.reset()
        detector.tick()
        now = Date(timeIntervalSince1970: 4)
        detector.tick()
        XCTAssertEqual(starts, 1)
    }

    func testSuppressDuringPendingStartDelayCancelsStart() {
        var now = Date(timeIntervalSince1970: 0)
        let holders = [client("zoom.us", bundle: "us.zoom.xos")]
        var starts = 0
        let detector = make(start: 4, now: { now }, clients: { holders })
        detector.onStart = { _ in starts += 1 }
        detector.tick()
        now = Date(timeIntervalSince1970: 2)
        detector.suppressUntilMicReleased() // ручная остановка до истечения startDelay
        for t in [3.0, 4.0, 5.0, 60.0] {
            now = Date(timeIntervalSince1970: t)
            detector.tick()
        }
        XCTAssertEqual(starts, 0)
        XCTAssertFalse(detector.isCallActive)
    }

    func testIsReadyTrueForInjectedClients() {
        let detector = make(now: { Date() }, clients: { [] })
        XCTAssertTrue(detector.isReady)
        detector.tick()
        XCTAssertTrue(detector.isReady)
    }

    func testNewClientStartsAndStopsWhileSuppressedArcKeepsInput() {
        var now = Date(timeIntervalSince1970: 0)
        let arc = client("Arc", bundle: "company.thebrowser.Browser", process: "company.thebrowser.browser.helper", pid: 10)
        let telemost = client("Телемост", bundle: "ru.yandex.desktop.telemost", pid: 20)
        var holders = [arc]
        var starts: [MicClient] = [], stops = 0
        let detector = make(start: 4, stop: 45, now: { now }, clients: { holders })
        detector.onStart = { starts.append($0) }
        detector.onStop = { stops += 1 }
        detector.tick()
        detector.suppressUntilMicReleased()
        now = Date(timeIntervalSince1970: 100)
        holders = [arc, telemost]
        detector.tick()
        now = Date(timeIntervalSince1970: 103.999); detector.tick()
        XCTAssertTrue(starts.isEmpty)
        now = Date(timeIntervalSince1970: 104); detector.tick()
        XCTAssertEqual(starts, [telemost])
        holders = [arc]
        now = Date(timeIntervalSince1970: 110); detector.tick()
        now = Date(timeIntervalSince1970: 155); detector.tick()
        XCTAssertEqual(stops, 1, "подавленный Arc не должен продлевать новый звонок")
    }

    func testSuppressionExpiresButRequiresNewStartDelay() {
        var now = Date(timeIntervalSince1970: 0)
        let holder = client("Arc", bundle: "company.thebrowser.Browser")
        var starts = 0
        let detector = make(now: { now }, clients: { [holder] })
        detector.onStart = { _ in starts += 1 }
        detector.suppressUntilMicReleased()
        now = Date(timeIntervalSince1970: 1799); detector.tick()
        XCTAssertEqual(starts, 0)
        now = Date(timeIntervalSince1970: 1800); detector.tick()
        XCTAssertEqual(starts, 0)
        now = Date(timeIntervalSince1970: 1804); detector.tick()
        XCTAssertEqual(starts, 1)
    }

    func testReleasingOneSuppressedClientDoesNotWaitForAllOthers() {
        var now = Date(timeIntervalSince1970: 0)
        let arc = client("Arc", bundle: "company.thebrowser.Browser", pid: 10)
        let telemost = client("Телемост", bundle: "ru.yandex.desktop.telemost", pid: 20)
        var holders = [arc, telemost]
        var starts: [MicClient] = []
        let detector = make(now: { now }, clients: { holders })
        detector.onStart = { starts.append($0) }
        detector.suppressUntilMicReleased()
        holders = [arc]; detector.tick()
        holders = [arc, telemost]; now = Date(timeIntervalSince1970: 10); detector.tick()
        now = Date(timeIntervalSince1970: 14); detector.tick()
        XCTAssertEqual(starts, [telemost])
    }

    func testReplacementClientDoesNotInheritPendingStartDelay() {
        var now = Date(timeIntervalSince1970: 0)
        var holders = [client("A", bundle: "app.a", pid: 1)]
        var starts = 0
        let detector = make(now: { now }, clients: { holders })
        detector.onStart = { _ in starts += 1 }
        detector.tick()
        now = Date(timeIntervalSince1970: 3)
        holders = [client("B", bundle: "app.b", pid: 2)]; detector.tick()
        now = Date(timeIntervalSince1970: 4); detector.tick()
        XCTAssertEqual(starts, 0)
        now = Date(timeIntervalSince1970: 7); detector.tick()
        XCTAssertEqual(starts, 1)
    }

    func testLongWindowlessHolderStopsAndWindowRearmsIt() {
        var now = Date(timeIntervalSince1970: 0)
        var window = false
        let holder = client("Arc", bundle: "company.thebrowser.Browser")
        var starts = 0, stops = 0, windowChecks = 0
        let detector = make(now: { now }, clients: { [holder] }, hasWindows: { _ in
            windowChecks += 1; return window
        })
        detector.onStart = { _ in starts += 1 }
        detector.onStop = { stops += 1 }
        detector.tick()
        now = Date(timeIntervalSince1970: 4); detector.tick()
        XCTAssertEqual(windowChecks, 1)
        now = Date(timeIntervalSince1970: 4 * 3600); detector.tick()
        now = Date(timeIntervalSince1970: 4 * 3600 + 45); detector.tick()
        XCTAssertEqual(stops, 1)
        window = true
        now = Date(timeIntervalSince1970: 4 * 3600 + 60); detector.tick()
        now = Date(timeIntervalSince1970: 4 * 3600 + 64); detector.tick()
        XCTAssertEqual(starts, 2)
    }

    func testActiveClientsOmitsCallerAndDoesNotThrow() {
        let own = getpid()
        let coldStart = CFAbsoluteTimeGetCurrent()
        _ = MicUsage.activeClients(excludingPID: own)
        let cold = CFAbsoluteTimeGetCurrent() - coldStart
        // Первый вызов не ждёт HAL; снимок строится асинхронно.
        let readyStart = CFAbsoluteTimeGetCurrent()
        while !MicUsage.isReady, CFAbsoluteTimeGetCurrent() - readyStart < 5 { usleep(1000) }
        let readyMs = (CFAbsoluteTimeGetCurrent() - readyStart) * 1000
        XCTAssertTrue(MicUsage.isReady)
        let clients = MicUsage.activeClients(excludingPID: own)
        XCTAssertFalse(clients.contains { $0.pid == own })
        for client in clients {
            XCTAssertFalse(client.appName.isEmpty)
            XCTAssertGreaterThan(client.pid, 0)
        }

        // Повторные вызовы читают снимок. Если слушатели не встали, полный опрос ~50 мс:
        // тогда не крутим 10_000 таких вызовов.
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpuBefore = Self.cpuSeconds(usage)
        let probe = 40
        let probeStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<probe {
            _ = MicUsage.activeClients(excludingPID: own)
        }
        var elapsed = CFAbsoluteTimeGetCurrent() - probeStart
        var iterations = probe
        if elapsed < 0.08 {
            let rest = 10_000 - probe
            let restStart = CFAbsoluteTimeGetCurrent()
            for _ in 0..<rest {
                _ = MicUsage.activeClients(excludingPID: own)
            }
            elapsed += CFAbsoluteTimeGetCurrent() - restStart
            iterations = 10_000
        }
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Self.cpuSeconds(usage) - cpuBefore
        let perCallUs = elapsed / Double(iterations) * 1_000_000
        let line = String(
            format: "cold_call_ms=%.3f ready_ms=%.2f holders=%d repeat_calls=%d wall_s=%.4f per_call_us=%.2f cpu_s=%.4f rss_mb=%.2f",
            cold * 1000, readyMs, clients.count, iterations, elapsed, perCallUs, cpu, Self.rssMB()
        )
        fputs(line + "\n", stderr)
        fflush(stderr)
        if let root = ProcessInfo.processInfo.environment["CALLRECORDER_HOME"] {
            try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            try? (line + "\n").write(to: URL(fileURLWithPath: root).appendingPathComponent("detect-bench.txt"),
                                       atomically: true, encoding: .utf8)
        }
        XCTAssertEqual(iterations, 10_000, "слушатели не удержали снимок, каждый вызов снова обходит HAL: \(line)")
        XCTAssertLessThan(perCallUs, 500, line)
    }

    private static func cpuSeconds(_ usage: rusage) -> Double {
        Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    }

    private static func rssMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Double(info.resident_size) / 1_048_576
    }
}
