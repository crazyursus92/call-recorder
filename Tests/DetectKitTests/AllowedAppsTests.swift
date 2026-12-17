import XCTest
@testable import DetectKit

final class AllowedAppsTests: XCTestCase {
    private let telemost = MicClient(pid: 20, processBundleID: "ru.yandex.desktop.telemost",
                                    appBundleID: "ru.yandex.desktop.telemost", appName: "Телемост")
    private let dia = MicClient(pid: 30, processBundleID: "company.thebrowser.dia.helper",
                               appBundleID: "company.thebrowser.dia", appName: "Dia")
    private let voiceInk = MicClient(pid: 40, processBundleID: "com.prakashjoshipax.VoiceInk",
                                    appBundleID: "com.prakashjoshipax.VoiceInk", appName: "VoiceInk")

    func testVoiceInkAndDiaNeverStartAndIgnoredLogIsOncePerAppearance() {
        var time = Date(timeIntervalSince1970: 0)
        var clients = [dia, voiceInk]
        var starts = 0
        var logs: [String] = []
        let detector = CallDetector(config: .init(), clients: { clients }, now: { time }, hasWindows: { _ in
            XCTFail("окна неразрешённых приложений не нужно опрашивать"); return false
        }, log: { logs.append($0) })
        detector.onStart = { _ in starts += 1 }
        for seconds in [0.0, 4, 45, 600, 15000] {
            time = Date(timeIntervalSince1970: seconds); detector.tick()
        }
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(logs.filter { $0.contains("ignored (not allowed)") }.count, 2)
        clients = []; detector.tick()
        clients = [dia]; detector.tick()
        XCTAssertEqual(logs.filter { $0.contains("ignored (not allowed)") }.count, 3)
    }

    func testDefaultTelemostAndZoomOwnerIncludingUppercaseHelperStart() {
        let zoom = MicClient(pid: 50, processBundleID: "US.ZOOM.aomhost", appBundleID: "US.ZOOM.XOS", appName: "Zoom")
        for client in [telemost, zoom] {
            var time = Date(timeIntervalSince1970: 0)
            var starts: [MicClient] = []
            let detector = CallDetector(config: .init(), clients: { [client] }, now: { time }, hasWindows: { _ in false })
            detector.onStart = { starts.append($0) }
            detector.tick()
            time = Date(timeIntervalSince1970: 3.999); detector.tick()
            XCTAssertTrue(starts.isEmpty)
            time = Date(timeIntervalSince1970: 4); detector.tick()
            XCTAssertEqual(starts, [client])
        }
    }

    func testDiaDoesNotExtendTelemostCall() {
        var time = Date(timeIntervalSince1970: 0)
        var clients = [dia, telemost]
        var started: MicClient?, stops = 0
        let detector = CallDetector(config: .init(), clients: { clients }, now: { time }, hasWindows: { _ in false })
        detector.onStart = { started = $0 }; detector.onStop = { stops += 1 }
        detector.tick()
        time = Date(timeIntervalSince1970: 4); detector.tick()
        XCTAssertEqual(started, telemost)
        clients = [dia]
        time = Date(timeIntervalSince1970: 10); detector.tick()
        time = Date(timeIntervalSince1970: 54.999); detector.tick()
        XCTAssertEqual(stops, 0)
        time = Date(timeIntervalSince1970: 55); detector.tick()
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(detector.isCallActive)
        time = Date(timeIntervalSince1970: 100); detector.tick()
        XCTAssertFalse(detector.isCallActive)
    }

    func testAllowlistMatchesOnlyExactOwnerAndExclusionsStillApply() {
        var config = DetectorConfig()
        XCTAssertFalse(config.allows(MicClient(pid: 1, processBundleID: "us.zoom.xos",
            appBundleID: "company.thebrowser.dia", appName: "Zoom")))
        XCTAssertFalse(config.allows(MicClient(pid: 1, processBundleID: "us.zoom.xos.helper",
            appBundleID: "us.zoom.xos.helper", appName: "Zoom")))
        config.allowedApps = []
        XCTAssertFalse(config.allows(telemost))
        config.allowedApps = [" RU.YANDEX.DESKTOP.TELEMOST "]
        XCTAssertTrue(config.allows(telemost))
        config.startDelay = 0
        config.exclusions = ["ru.yandex"]
        let detector = CallDetector(config: config, clients: { [self.telemost] },
                                    now: { Date() }, hasWindows: { _ in false })
        detector.onStart = { _ in XCTFail("исключения применяются поверх разрешений") }
        detector.tick()
        XCTAssertFalse(detector.isCallActive)
    }

    func testChangingAllowlistDropsOldCandidateAndStopsActiveCall() {
        var time = Date(timeIntervalSince1970: 0)
        var config = DetectorConfig()
        var starts = 0, stops = 0
        let detector = CallDetector(config: config, clients: { [self.telemost, self.dia] },
                                    now: { time }, hasWindows: { _ in false })
        detector.onStart = { _ in starts += 1 }; detector.onStop = { stops += 1 }
        detector.tick()
        time = Date(timeIntervalSince1970: 3)
        config.allowedApps = []; detector.update(config: config); detector.tick()
        time = Date(timeIntervalSince1970: 20); detector.tick()
        XCTAssertEqual(starts, 0)
        config.allowedApps = [telemost.appBundleID]; detector.update(config: config); detector.tick()
        time = Date(timeIntervalSince1970: 24); detector.tick()
        XCTAssertEqual(starts, 1)
        config.allowedApps = []; detector.update(config: config); detector.tick()
        time = Date(timeIntervalSince1970: 69); detector.tick()
        XCTAssertEqual(stops, 1)
    }
}
