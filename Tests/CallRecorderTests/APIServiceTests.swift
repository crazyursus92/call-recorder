import XCTest
import SettingsBridge
import AppKit
import APIKit
@testable import CallRecorder

private final class FakeServer: APIServing {
    let port: UInt16
    var failure: Error?
    var stops = 0
    init(port: UInt16) { self.port = port }
    func start() async throws -> UInt16 { if let failure { throw failure }; return port }
    func stop() { stops += 1 }
}

private final class FakeFiles: APIFileStore {
    var endpoint: UInt16?
    var tokens = 0
    func loadOrCreateToken() throws -> String { tokens += 1; return "token" }
    func writeEndpoint(port: UInt16, pid: Int32) throws { endpoint = port }
    func removeEndpoint(pid: Int32) { endpoint = nil }
}

private struct PortBusy: LocalizedError { var errorDescription: String? { "порт занят" } }

private struct FakeControl: RecorderControl {
    func status() async -> APIStatus { APIStatus(state: .idle, autoRecord: false, appVersion: "1") }
    func perform(_ command: APICommand) async -> APICommandResult {
        APICommandResult(outcome: .busy, changed: false, status: await status())
    }
    func recordingFolders() async -> [URL] { [] }
}

@MainActor
private final class Fixture {
    let prefs = DiagnosticPreferences()
    let files = FakeFiles()
    var servers: [FakeServer] = []
    var failure: Error?
    var reported: [String?] = []
    var service: APIService!

    init() {
        AppSettings.registerDefaults(preferences: prefs)
        service = APIService(control: FakeControl(), files: files, preferences: prefs, makeServer: { [unowned self] port, _, _ in
            let s = FakeServer(port: port); s.failure = failure; servers.append(s); return s
        }, report: { [unowned self] in reported.append($0) })
    }

    func apply(enabled: Bool? = nil) async {
        if let enabled { prefs.set(enabled, forKey: Keys.apiEnabled) }
        service.apply()
        await service.startTask?.value
    }
}

@MainActor
final class APIServiceTests: XCTestCase {
    func testDisabledByDefault() async {
        let f = Fixture()
        await f.apply()
        XCTAssertTrue(f.servers.isEmpty)
        XCTAssertEqual(f.files.tokens, 0)
        XCTAssertEqual(f.prefs.integer(forKey: Keys.apiPort), 8799)
    }

    func testEnableChangePortDisable() async {
        let f = Fixture()
        await f.apply(enabled: true)
        XCTAssertEqual(f.files.endpoint, 8799)
        await f.apply()
        XCTAssertEqual(f.servers.count, 1, "без изменений сервер не перезапускается")

        f.prefs.set(9000, forKey: Keys.apiPort)
        await f.apply()
        XCTAssertEqual(f.servers[0].stops, 1)
        XCTAssertEqual(f.files.endpoint, 9000)

        await f.apply(enabled: false)
        XCTAssertEqual(f.servers[1].stops, 1)
        XCTAssertNil(f.files.endpoint)
    }

    func testDisabledWhileStarting() async {
        let f = Fixture()
        f.prefs.set(true, forKey: Keys.apiEnabled)
        f.service.apply()
        let starting = f.service.startTask
        await f.apply(enabled: false)
        await starting?.value
        XCTAssertNil(f.files.endpoint)
        XCTAssertTrue(f.servers.isEmpty)
    }

    func testBusyPortReportsAndRetries() async {
        let f = Fixture()
        f.failure = PortBusy()
        await f.apply(enabled: true)
        XCTAssertNil(f.files.endpoint)
        XCTAssertTrue(f.service.error?.contains("8799") ?? false)
        XCTAssertEqual(f.reported.last ?? nil, f.service.error)

        f.failure = nil
        await f.apply()
        XCTAssertNil(f.service.error)
        XCTAssertEqual(f.files.endpoint, 8799)
        f.service.stop()
        XCTAssertNil(f.files.endpoint)
    }

    func testSettingsBridgeToggleAndCopy() throws {
        let prefs = DiagnosticPreferences()
        var clipboard: [String] = []
        var changes = 0
        var services = SettingsServices()
        services.changed = { changes += 1 }
        services.token = { "test-buffer-token" }
        services.copy = { clipboard.append($0) }
        let host = SettingsBridgeHost(preferences: prefs, services: services,
                                      root: FileManager.default.temporaryDirectory, folderLocked: true)
        _ = host.handle(.copyToken)
        XCTAssertEqual(clipboard, [])
        _ = host.handle(.toggle(.api, true))
        XCTAssertTrue(prefs.bool(forKey: Keys.apiEnabled))
        host.apiState("занят")
        XCTAssertEqual(host.handle(.refreshPermissions).state.apiNotice?.text, "занят")
        let response = host.handle(.copyToken)
        XCTAssertEqual(clipboard, ["test-buffer-token"])
        XCTAssertEqual(response.state.apiNotice?.text, "Токен скопирован.")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(response), as: UTF8.self).contains("test-buffer-token"))
        host.flush()
        XCTAssertEqual(changes, 1)
    }
}
