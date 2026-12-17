import XCTest
@testable import CallRecorder

@MainActor
final class FakeURLTarget: URLCommandTarget {
    var urlPhase: RecorderController.Phase = .idle
    var starts = 0, stops = 0, controls = 0
    var libraries: [String?] = []
    var splits = 0
    var models = 0
    func urlShowModels() { models += 1 }
    func urlStartRecording() { starts += 1; urlPhase = .recording }
    func urlStopRecording() { stops += 1; urlPhase = .saving }
    func urlSplitRecording() { splits += 1 }
    func urlShowControl() { controls += 1 }
    func urlShowLibrary(meeting: String?) { libraries.append(meeting) }
}

@MainActor
final class URLCommandTests: XCTestCase {
    private var logs: [(String, String)] = []
    private var enabled = true
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    private func router(_ t: URLCommandTarget) -> URLCommandRouter {
        URLCommandRouter(target: t, enabled: { [unowned self] in enabled }, now: { [unowned self] in clock },
                         log: { [unowned self] in logs.append(($0, $1)) })
    }

    func testParse() {
        XCTAssertEqual(URLCommand.parse("callrecorder://start"), .start)
        XCTAssertEqual(URLCommand.parse("CallRecorder://STOP"), .stop)
        XCTAssertEqual(URLCommand.parse("callrecorder://control/"), .control)
        for bad in ["callrecorder://start?x=1", "callrecorder://start/now", "callrecorder://start#f",
                    "callrecorder://toggle", "callrecorder://", "other://start", "callrecorder:start",
                    "callrecorder://user@start", "callrecorder://start:80", ""] {
            XCTAssertNil(URLCommand.parse(bad), bad)
        }
    }

    func testLibraryAndMeetingLinks() {
        XCTAssertEqual(URLCommand.parse("callrecorder://library"), .library)
        XCTAssertEqual(URLCommand.parse("callrecorder://library/"), .library)
        XCTAssertEqual(URLCommand.parse("callrecorder://meeting/20261216-120000-ab3z"), .meeting)
        XCTAssertEqual(URLCommand.meetingID("callrecorder://meeting/20261216-120000-ab3z/"), "20261216-120000-ab3z")
        for bad in ["callrecorder://meeting", "callrecorder://meeting/", "callrecorder://meeting/abc", "callrecorder://meeting/../etc",
                    "callrecorder://meeting/20261216-120000-AB3Z", "callrecorder://meeting/20261216-120000-ab3z?x=1",
                    "callrecorder://meeting/20261216-120000-ab3z#f", "callrecorder://meeting/20261216-120000-ab3z/x",
                    "callrecorder://library/x", "callrecorder://library?x=1"] {
            XCTAssertNil(URLCommand.parse(bad), bad)
        }
        XCTAssertNil(URLCommand.meetingID("callrecorder://start"))
    }

    func testLibraryLinksRouteToTargetWithoutTouchingRecording() {
        let t = FakeURLTarget(), r = router(t)
        t.urlPhase = .recording
        XCTAssertEqual(r.handle("callrecorder://library"), .libraryShown)
        XCTAssertEqual(r.handle("callrecorder://meeting/20261216-120000-ab3z"), .libraryShown)
        XCTAssertEqual(r.handle("callrecorder://meeting/nope"), .ignoredUnknown)
        XCTAssertEqual(t.libraries, [nil, "20261216-120000-ab3z"])
        XCTAssertEqual([t.starts, t.stops, t.splits], [0, 0, 0])
        enabled = false
        XCTAssertEqual(r.handle("callrecorder://library"), .ignoredDisabled)
        XCTAssertEqual(t.libraries.count, 2)
    }

    func testModelsLinkOpensSheetWithoutTouchingRecording() {
        let t = FakeURLTarget(), r = router(t)
        t.urlPhase = .recording
        XCTAssertEqual(r.handle("callrecorder://models"), .modelsShown)
        XCTAssertEqual(r.handle("callrecorder://models?x=1"), .ignoredUnknown)
        XCTAssertNil(URLCommand.parse("callrecorder://models/large-v3"))
        XCTAssertEqual(t.models, 1)
        XCTAssertEqual([t.starts, t.stops, t.splits], [0, 0, 0])
        enabled = false
        XCTAssertEqual(r.handle("callrecorder://models"), .ignoredDisabled)
        XCTAssertEqual(t.models, 1)
    }

    func testStartAndStopAreIdempotent() {
        let t = FakeURLTarget(), r = router(t)
        XCTAssertEqual(r.handle("callrecorder://start"), .started)
        XCTAssertEqual(r.handle("callrecorder://start"), .startIgnoredBusy, "повторный start не трогает запись")
        XCTAssertEqual(t.starts, 1)
        XCTAssertEqual(r.handle("callrecorder://stop"), .stopped)
        XCTAssertEqual(r.handle("callrecorder://stop"), .stopIgnoredNotRecording, "saving — не останавливаем повторно")
        XCTAssertEqual(r.handle("callrecorder://start"), .startIgnoredBusy, "во время сохранения не стартуем")
        t.urlPhase = .idle
        XCTAssertEqual(r.handle("callrecorder://stop"), .stopIgnoredNotRecording, "stop в простое не начинает запись")
        XCTAssertEqual(t.starts, 1)
        XCTAssertEqual(t.stops, 1)
        XCTAssertEqual(logs.map(\.0), ["start", "start", "stop", "stop", "start", "stop"])
        XCTAssertEqual(logs.last?.1, "ignored: not recording")
    }

    func testControlUnknownAndDisabled() {
        let t = FakeURLTarget(), r = router(t)
        t.urlPhase = .recovering
        XCTAssertEqual(r.handle("callrecorder://control"), .controlShown)
        XCTAssertEqual(t.controls, 1)
        XCTAssertEqual(r.handle("callrecorder://toggle"), .ignoredUnknown)
        XCTAssertEqual(logs.last?.0, "unknown")
        enabled = false
        t.urlPhase = .idle
        for cmd in ["start", "stop", "control"] {
            XCTAssertEqual(r.handle("callrecorder://\(cmd)"), .ignoredDisabled)
        }
        XCTAssertEqual(t.starts + t.stops, 0)
        XCTAssertEqual(t.controls, 1)
        XCTAssertEqual(logs.last?.1, "ignored: disabled in settings")
    }

    func testStartDuringLaunchIsDeferredUntilIdle() {
        let t = FakeURLTarget(), r = router(t)
        t.urlPhase = .recovering
        XCTAssertEqual(r.handle("callrecorder://start"), .startDeferred)
        r.stateChanged()
        XCTAssertEqual(t.starts, 0)
        t.urlPhase = .idle
        r.stateChanged()
        XCTAssertEqual(t.starts, 1)
        XCTAssertNil(r.pendingStartSince)
        t.urlPhase = .idle
        r.stateChanged()
        XCTAssertEqual(t.starts, 1, "отложенный старт выполняется один раз")
        XCTAssertEqual(logs.last?.1, "started (deferred)")
    }

    func testDeferredStartCancelledByStopDroppedByAutoRecordingAndExpires() {
        let t = FakeURLTarget(), r = router(t)
        t.urlPhase = .recovering
        r.handle("callrecorder://start")
        XCTAssertEqual(r.handle("callrecorder://stop"), .stopCancelledPending)
        t.urlPhase = .idle; r.stateChanged()
        XCTAssertEqual(t.starts, 0)

        t.urlPhase = .recovering
        r.handle("callrecorder://start")
        t.urlPhase = .recording; r.stateChanged()       // автозапись успела начаться
        t.urlPhase = .idle; r.stateChanged()
        XCTAssertEqual(t.starts, 0)

        t.urlPhase = .recovering
        r.handle("callrecorder://start")
        clock += URLCommandRouter.pendingLifetime + 1
        t.urlPhase = .idle; r.stateChanged()
        XCTAssertEqual(t.starts, 0, "устаревший отложенный старт не выполняется")

        enabled = true
        t.urlPhase = .recovering
        r.handle("callrecorder://start")
        enabled = false                                 // настройку выключили, пока шёл запуск
        t.urlPhase = .idle; r.stateChanged()
        XCTAssertEqual(t.starts, 0)
    }

    func testWithRealControllerLaunchedByURL() throws {
        let h = try Harness()
        let r = router(AppURLTarget(controller: h.controller, showControl: {}))
        XCTAssertEqual(h.controller.phase, .recovering)
        XCTAssertEqual(r.handle("callrecorder://start"), .startDeferred, "приложение ещё запускается")
        h.boot()
        r.stateChanged()
        XCTAssertEqual(h.controller.phase, .recording)
        XCTAssertTrue(h.controller.session?.manual == true)
        XCTAssertEqual(r.handle("callrecorder://start"), .startIgnoredBusy)
        XCTAssertEqual(r.handle("callrecorder://stop"), .stopped)
        XCTAssertEqual(h.controller.phase, .saving)
        XCTAssertEqual(r.handle("callrecorder://stop"), .stopIgnoredNotRecording)
        h.exec.drain()
        XCTAssertEqual(h.controller.phase, .idle)
        XCTAssertEqual(r.handle("callrecorder://stop"), .stopIgnoredNotRecording)
        XCTAssertEqual(h.controller.phase, .idle, "stop не начинает новую запись")
        XCTAssertEqual(h.captures.count, 1)
    }

    func testForwardRequiresToken() {
        XCTAssertEqual(URLForward.parse(["url": "callrecorder://stop", "token": "t"], expectedToken: "t"), "callrecorder://stop")
        XCTAssertNil(URLForward.parse(["url": "callrecorder://stop", "token": "x"], expectedToken: "t"))
        XCTAssertNil(URLForward.parse(["url": "callrecorder://stop"], expectedToken: "t"))
        XCTAssertNil(URLForward.parse(["url": "callrecorder://stop", "token": ""], expectedToken: ""))
    }

    func testSettingDefaultOnAndPlistDeclaresScheme() throws {
        let prefs = DiagnosticPreferences()
        AppSettings.registerDefaults(preferences: prefs)
        XCTAssertTrue(prefs.bool(forKey: Keys.urlCommands))
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Info.plist")
        let dict = try XCTUnwrap(NSDictionary(contentsOf: plist) as? [String: Any])
        let types = try XCTUnwrap(dict["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertEqual(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }, ["callrecorder"])
    }
}
