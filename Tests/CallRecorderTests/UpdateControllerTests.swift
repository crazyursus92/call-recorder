import AppKit
import ProcessingLock
import XCTest
import SettingsBridge
@testable import CallRecorder

@MainActor
private final class StubSource: UpdateSource {
    var found: Result<UpdateRelease?, Error> = .success(UpdateRelease(version: "0.2.0", build: 12, notes: "Что нового"))
    var prepareError: Error?
    var losesPermissions = false
    var launchError: Error?
    var checks = 0, prepares = 0
    let launched = Flag()

    final class Flag: @unchecked Sendable { var count = 0 }
    struct Boom: LocalizedError { var errorDescription: String? { "сбой" } }

    func check() async throws -> UpdateRelease? { checks += 1; return try found.get() }

    func prepare(_ release: UpdateRelease, progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedRelease {
        prepares += 1
        progress(0.4)
        if let prepareError { throw prepareError }
        let flag = launched, error = launchError
        return PreparedRelease(build: release.build, losesPermissions: losesPermissions) {
            if let error { throw error }
            flag.count += 1
        }
    }
}

@MainActor
private final class Rig {
    let source = StubSource()
    let preferences = DiagnosticPreferences()
    var busy = false, downloading = false, agree = true
    var questions = 0, exits = 0
    var whileAsking: () -> Void = {}
    var date = Date(timeIntervalSince1970: 1_800_000_000)
    lazy var controller = make(source)

    func make(_ source: UpdateSource?, temporary: Bool = false) -> UpdateController {
        let host = UpdateController.Host(
            isBusy: { self.busy },
            modelDownloading: { self.downloading },
            confirmInterrupt: { answer in
                self.questions += 1
                self.whileAsking()
                answer(self.agree)
            },
            exit: { launch in
                guard !self.busy, (try? launch()) != nil else { return false }
                self.exits += 1
                return true
            })
        return UpdateController(source: source, version: "0.1.0", build: 5, temporarySignature: temporary,
                                preferences: preferences, host: host, now: { self.date })
    }

    func check() async { controller.check(); await controller.task?.value }
    func install() async { controller.install(); await controller.task?.value }
}

@MainActor
final class UpdateControllerTests: XCTestCase {
    func testUnconfiguredBuildStaysOffAndHidesMenuItem() async {
        let rig = Rig()
        let c = rig.make(nil, temporary: true)
        c.schedule()
        c.check()
        c.install()
        XCTAssertEqual(c.status.phase, .disabled)
        XCTAssertNil(c.status.menuTitle)
        XCTAssertNil(c.scheduledAt)
        XCTAssertNil(c.task)
        XCTAssertFalse(c.status.losesPermissions)
        XCTAssertEqual(c.status.text, "Обновления в этой сборке не настроены.")
    }

    func testCheckFindsVersionAndRemembersDate() async {
        let rig = Rig()
        XCTAssertEqual(rig.controller.status.menuTitle, "Проверить обновления…")
        await rig.check()
        XCTAssertEqual(rig.controller.status.phase, .available)
        XCTAssertEqual(rig.controller.status.menuTitle, "Обновить до 0.2.0…")
        XCTAssertEqual(rig.controller.status.lastCheck, rig.date)
        XCTAssertEqual(rig.make(rig.source).status.lastCheck, rig.date)
        rig.source.found = .success(nil)
        await rig.check()
        XCTAssertEqual(rig.controller.status.phase, .upToDate)
        XCTAssertNil(rig.controller.status.newVersion)
    }

    func testCheckFailureShowsErrorAndKeepsFoundVersion() async {
        let rig = Rig()
        await rig.check()
        rig.source.found = .failure(StubSource.Boom())
        await rig.check()
        XCTAssertEqual(rig.controller.status.phase, .failed)
        XCTAssertEqual(rig.controller.status.error, "сбой")
        XCTAssertTrue(rig.controller.status.canInstall)
    }

    func testInstallLaunchesHelperThroughExit() async {
        let rig = Rig()
        await rig.check()
        await rig.install()
        XCTAssertEqual(rig.controller.status.phase, .installing)
        XCTAssertEqual(rig.source.launched.count, 1)
        XCTAssertEqual(rig.exits, 1)
        XCTAssertEqual(rig.questions, 0)
    }

    func testInstallWaitsForRecordingToEnd() async {
        let rig = Rig()
        await rig.check()
        rig.busy = true
        await rig.install()
        XCTAssertEqual(rig.controller.status.phase, .waitingRecording)
        XCTAssertEqual(rig.source.launched.count, 0)
        rig.controller.check()   // во время ожидания новые проверки не идут
        XCTAssertEqual(rig.controller.status.phase, .waitingRecording)
        rig.controller.recordingStateChanged()
        XCTAssertEqual(rig.exits, 0)
        rig.busy = false
        rig.controller.recordingStateChanged()
        XCTAssertEqual(rig.exits, 1)
        XCTAssertEqual(rig.source.launched.count, 1)
        XCTAssertEqual(rig.source.prepares, 1)
    }

    func testModelDownloadAsksFirst() async {
        let rig = Rig()
        await rig.check()
        rig.downloading = true
        rig.agree = false
        await rig.install()
        XCTAssertEqual(rig.questions, 1)
        XCTAssertEqual(rig.exits, 0)
        XCTAssertEqual(rig.controller.status.phase, .available)
        rig.agree = true
        await rig.install()
        XCTAssertEqual(rig.exits, 1)
        XCTAssertEqual(rig.source.prepares, 1, "скачанное не качаем повторно")
    }

    func testRecordingStartedDuringQuestionPostponesInstall() async {
        let rig = Rig()
        await rig.check()
        rig.downloading = true
        rig.whileAsking = { rig.busy = true }
        await rig.install()
        XCTAssertEqual(rig.controller.status.phase, .waitingRecording)
        XCTAssertEqual(rig.exits, 0)
    }

    func testDownloadFailureCanBeRetried() async {
        let rig = Rig()
        await rig.check()
        rig.source.prepareError = StubSource.Boom()
        await rig.install()
        XCTAssertEqual(rig.controller.status.phase, .failed)
        XCTAssertEqual(rig.controller.status.error, "сбой")
        rig.source.prepareError = nil
        await rig.install()
        XCTAssertEqual(rig.exits, 1)
        XCTAssertEqual(rig.source.prepares, 2)
    }

    func testHelperFailureKeepsAppRunning() async {
        let rig = Rig()
        rig.source.launchError = StubSource.Boom()
        await rig.check()
        await rig.install()
        XCTAssertEqual(rig.controller.status.phase, .failed)
        XCTAssertEqual(rig.exits, 0)
    }

    func testPermissionWarning() async {
        let rig = Rig()
        XCTAssertTrue(rig.make(rig.source, temporary: true).status.losesPermissions)
        rig.source.losesPermissions = true
        await rig.check()
        XCTAssertFalse(rig.controller.status.losesPermissions)
        rig.busy = true
        await rig.install()
        XCTAssertTrue(rig.controller.status.losesPermissions)
    }

    func testDailyScheduleWithToleranceAndSwitch() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(UpdateController.delay(lastCheck: nil, now: now), UpdateController.startDelay)
        XCTAssertEqual(UpdateController.delay(lastCheck: now.addingTimeInterval(-3600), now: now), 23 * 3600)
        // Проспали неделю: одна проверка вскоре после запуска, а не семь.
        XCTAssertEqual(UpdateController.delay(lastCheck: now.addingTimeInterval(-7 * 86400), now: now), UpdateController.startDelay)
        XCTAssertEqual(UpdateController.delay(lastCheck: now.addingTimeInterval(86400 * 30), now: now), UpdateController.interval)

        let rig = Rig()
        rig.controller.schedule()
        XCTAssertNotNil(rig.controller.scheduledAt)
        rig.preferences.set(false, forKey: Keys.updateAuto)
        rig.controller.schedule()
        XCTAssertNil(rig.controller.scheduledAt)
    }

    func testBundleWithoutUpdateKeysHasNoSource() {
        let update = AppUpdate(root: FileManager.default.temporaryDirectory, bundle: Bundle(for: Self.self))
        XCTAssertNil(update.config)
        XCTAssertNil(update.source)
        XCTAssertNil(update.lastFailure())
        XCTAssertFalse(update.temporarySignature)
    }

    func testModelDownloadIsSeenByItsLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(UpdateController.modelDownloading(root: root))
        let folder = root.appendingPathComponent("models/whisperkit/large-v3-turbo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var lock: RecordingProcessingLock? = try RecordingProcessingLock(directory: folder, name: ".install.lock")
        XCTAssertTrue(UpdateController.modelDownloading(root: root))
        withExtendedLifetime(lock) {}
        lock = nil
        XCTAssertFalse(UpdateController.modelDownloading(root: root))
    }

    func testStatusRoundTripThroughPlist() throws {
        var s = UpdateStatus(phase: .downloading, version: "0.1.0", build: 5)
        s.newVersion = "0.2.0"; s.notes = "Заметки"; s.percent = 40; s.losesPermissions = true
        s.lastCheck = Date(timeIntervalSince1970: 1_800_000_000); s.error = "сбой"
        let info = s.dictionary()
        XCTAssertTrue(PropertyListSerialization.propertyList(info, isValidFor: .binary))
        XCTAssertEqual(UpdateStatus(dictionary: info), s)
        XCTAssertNil(UpdateStatus(dictionary: ["phase": "x"]))
        XCTAssertEqual(s.menuTitle, "Обновление: качаю 40 %")
    }

    func testSettingsBridgeSendsCommandsAndShowsStatus() {
        var sent: [ControlCommand] = []
        let preferences = DiagnosticPreferences()
        var changes = 0
        var services = SettingsServices()
        services.changed = { changes += 1 }
        services.send = { sent.append($0) }
        let host = SettingsBridgeHost(preferences: preferences, services: services,
                                      root: FileManager.default.temporaryDirectory, folderLocked: true)
        _ = host.handle(.connect)
        host.updateStatus(UpdateStatus(phase: .disabled, version: "0.1.0", build: 5))
        let disabled = host.handle(.checkUpdates).state.update
        XCTAssertFalse(disabled.enabled)
        XCTAssertFalse(disabled.canInstall)
        XCTAssertEqual(sent, [.requestUpdateStatus])
        var found = UpdateStatus(phase: .available, version: "0.1.0", build: 5)
        found.newVersion = "0.2.0"
        found.notes = "Заметки"
        found.losesPermissions = true
        host.updateStatus(found)
        let available = host.handle(.checkUpdates).state.update
        XCTAssertTrue(available.canInstall)
        XCTAssertEqual(available.newVersion, "0.2.0")
        XCTAssertEqual(available.notes, "Заметки")
        XCTAssertNotNil(available.warning)
        XCTAssertFalse(host.handle(.installUpdate).state.update.canInstall)
        _ = host.handle(.installUpdate)
        _ = host.handle(.toggle(.updateAuto, false))
        host.flush()
        XCTAssertEqual(sent, [.requestUpdateStatus, .checkForUpdates, .installUpdate])
        XCTAssertEqual(preferences.object(forKey: Keys.updateAuto) as? Bool, false)
        XCTAssertEqual(changes, 1)

        found.phase = .downloading
        found.percent = 40
        host.updateStatus(found)
        let downloading = host.handle(.checkUpdates).state.update
        XCTAssertTrue(downloading.busy)
        XCTAssertTrue(downloading.text.contains("40 %"))
        XCTAssertFalse(downloading.canInstall)
        XCTAssertEqual(sent.count, 3)

        found.phase = .failed
        found.error = "Подпись не прошла проверку"
        host.updateStatus(found)
        XCTAssertEqual(host.handle(.refreshPermissions).state.update.error, found.error)
    }
}
