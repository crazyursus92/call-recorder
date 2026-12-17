import CryptoKit
import Darwin
import Foundation
@testable import UpdateKit
import XCTest

final class UpdateKitTests: XCTestCase {
    func testConfiguredFeedRequiresKeysAndHTTPS() throws {
        let f = try Fixture()
        let app = try f.makeApp(name: "WithFeed.app", build: 1, extra: [
            "CRUpdateFeedURL": "https://updates.example.test/channel",
            "CRUpdatePublicKeys": [f.key.publicKey.rawRepresentation.base64EncodedString()],
        ])
        let config = try XCTUnwrap(UpdateConfig(bundle: try XCTUnwrap(Bundle(url: app)), root: f.root))
        XCTAssertEqual(config.manifestURL.absoluteString, "https://updates.example.test/channel/latest.json")
        XCTAssertNil(UpdateConfig(bundle: try XCTUnwrap(Bundle(url: f.app)), root: f.root))
        XCTAssertFalse(UpdateConfig.accepts(try XCTUnwrap(URL(string: "http://updates.example.test"))))
    }

    func testWrongKeyAndChangedManifestByte() async throws {
        let f = try Fixture()
        let original = try f.publish(key: .init())
        await rejects("signature") { _ = try await f.updater.check() }
        _ = try f.publish()
        let json = f.feed.appendingPathComponent("latest.json")
        var data = try Data(contentsOf: json)
        data.append(0x20)
        try data.write(to: json)
        await rejects("signature") { _ = try await f.updater.check() }
        XCTAssertEqual(original.archive, "CallRecorder-2.0.0-2.zip")
    }

    func testOldAndIncompatibleBuildsAreNotOffered() async throws {
        let f = try Fixture()
        _ = try f.publish(build: 1)
        let old = try await f.updater.check()
        XCTAssertNil(old)
        _ = try f.publish(minOS: "9999.1")
        let incompatible = try await f.updater.check()
        XCTAssertNil(incompatible)
    }

    func testWrongManifestBundleIDAndArchiveWithPath() async throws {
        let f = try Fixture()
        _ = try f.publish(id: "dev.other.CallRecorder")
        await rejects("bundle_id") { _ = try await f.updater.check() }
        _ = try f.publish(archiveName: "../CallRecorder.zip")
        await rejects("archive_name") { _ = try await f.updater.check() }
    }

    func testArchiveSizeAndChecksum() async throws {
        let f = try Fixture()
        let archive = try f.pack(try f.makeApp(build: 2))
        let valid = try Data(contentsOf: archive)
        _ = try f.publish(data: valid, size: Int64(valid.count - 1))
        let oversized = try await f.checked()
        await rejects("size") { _ = try await f.updater.prepare(oversized) }

        _ = try f.publish(data: valid)
        let changed = try await f.checked()
        var bytes = valid
        bytes[10] ^= 1
        try bytes.write(to: f.feed.appendingPathComponent(changed.archive))
        await rejects("hash") { _ = try await f.updater.prepare(changed) }
    }

    func testArchiveWithTraversalAndTwoApps() async throws {
        let f = try Fixture()
        let app = try f.makeApp(build: 2)
        let archive = try f.pack(app)
        let source = try Data(contentsOf: archive)
        let from = Data("CallRecorder.app/Contents/".utf8)
        let to = Data("CallRecorder.app/../escape".utf8)
        XCTAssertEqual(from.count, to.count)
        var changed = source
        var position = changed.startIndex
        while let range = changed.range(of: from, in: position..<changed.endIndex) {
            changed.replaceSubrange(range, with: to)
            position = range.upperBound
        }
        XCTAssertNotEqual(changed, source)
        _ = try f.publish(data: changed)
        let traversal = try await f.checked()
        await rejects("archive") { _ = try await f.updater.prepare(traversal) }

        _ = try f.makeApp(name: "Other.app", build: 2, parent: app.deletingLastPathComponent())
        let two = try f.pack(app.deletingLastPathComponent(), keepParent: false)
        _ = try f.publish(data: Data(contentsOf: two))
        let multiple = try await f.checked()
        await rejects("archive") { _ = try await f.updater.prepare(multiple) }
    }

    func testExternalSymlinkFailsAndInternalSymlinkWorks() async throws {
        let f = try Fixture()
        let bad = try f.makeApp(build: 2, link: "/private/tmp")
        _ = try f.publish(data: Data(contentsOf: f.pack(bad)))
        let outside = try await f.checked()
        await rejects("archive") { _ = try await f.updater.prepare(outside) }

        let good = try f.makeApp(build: 2, link: "data.txt")
        _ = try f.publish(data: Data(contentsOf: f.pack(good)))
        let inside = try await f.checked()
        let prepared = try await f.updater.prepare(inside)
        XCTAssertTrue(prepared.losesPermissions)
    }

    func testBundleIdentityVersionBuildAndSignature() async throws {
        let f = try Fixture()
        let wrongID = try f.makeApp(build: 2, id: "dev.other.CallRecorder")
        let wrongVersion = try f.makeApp(build: 2, version: "2.0.1")
        let wrongBuild = try f.makeApp(build: 3, version: "2.0.0")
        for app in [wrongID, wrongVersion, wrongBuild] {
            _ = try f.publish(data: Data(contentsOf: f.pack(app)))
            let manifest = try await f.checked()
            await rejects("bundle") { _ = try await f.updater.prepare(manifest) }
        }
        let broken = try f.makeApp(build: 2)
        try Data("changed".utf8).write(to: broken.appendingPathComponent("Contents/Resources/data.txt"))
        _ = try f.publish(data: Data(contentsOf: f.pack(broken)))
        let manifest = try await f.checked()
        await rejects("codesign") { _ = try await f.updater.prepare(manifest) }
    }

    func testCancellationCleansWorkingFiles() async throws {
        let f = try Fixture()
        let app = try f.makeApp(build: 2)
        _ = try f.publish(data: Data(contentsOf: f.pack(app)))
        let manifest = try await f.checked()
        do {
            _ = try await f.updater.prepare(manifest) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
            XCTFail("Ожидалась отмена загрузки")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let names = try FileManager.default.contentsOfDirectory(atPath: f.config.workDirectory.path)
        XCTAssertFalse(names.contains(where: { $0.hasPrefix("attempt-") }))
    }

    func testSuccessfulExchangeKeepsBackupUntilConfirmation() async throws {
        let f = try Fixture()
        let prepared = try await f.prepare()
        var runtime = f.runtime()
        runtime.launch = { app, _ in
            XCTAssertEqual(try UpdateBundle.Info(app).build, 2)
            XCTAssertEqual(try UpdateBundle.Info(prepared.newApp).build, 1)
            UpdateInstaller.confirmStarted(config: f.configuration(build: 2))
            return .init(isRunning: { true }, stop: { XCTFail("Подтверждённое приложение остановили") })
        }
        try UpdateInstaller.install(attempt: prepared.attempt, parent: 42, config: f.config, runtime: runtime)
        XCTAssertEqual(try UpdateBundle.Info(f.app).build, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.newApp.path))
    }

    func testRollbackAndNoRepeatForFailedBuild() async throws {
        let f = try Fixture()
        let prepared = try await f.prepare()
        var runtime = f.runtime()
        var launched: [Int] = []
        runtime.launch = { app, _ in
            launched.append(try UpdateBundle.Info(app).build)
            return .init(isRunning: { false }, stop: {})
        }
        XCTAssertThrowsError(try UpdateInstaller.install(attempt: prepared.attempt, parent: 42, config: f.config, runtime: runtime))
        XCTAssertEqual(launched, [2, 1])
        XCTAssertEqual(try UpdateBundle.Info(f.app).build, 1)
        XCTAssertEqual(UpdateInstaller.lastFailure(config: f.config)?.build, 2)
        XCTAssertNil(UpdateInstaller.lastFailure(config: f.config))
        let retry = try await f.updater.check()
        XCTAssertNil(retry)
        await rejects("ineligible") { _ = try await f.updater.prepare(prepared.manifest) }
        _ = try f.publish(build: 3)
        let next = try await f.checked()
        XCTAssertEqual(next.build, 3)
    }

    func testConfirmationAndParentTimeoutsUseInjectedClock() async throws {
        let f = try Fixture()
        let prepared = try await f.prepare()
        var runtime = f.runtime()
        var ticks: TimeInterval = 0
        runtime.now = { ticks }
        runtime.sleep = { ticks += $0 }
        runtime.parentIsRunning = { _ in true }
        XCTAssertThrowsError(try UpdateInstaller.install(attempt: prepared.attempt, parent: 42, config: f.config, runtime: runtime)) {
            XCTAssertEqual(($0 as? UpdateError)?.code, "parent")
        }
        XCTAssertGreaterThanOrEqual(ticks, 30)
        XCTAssertEqual(try UpdateBundle.Info(f.app).build, 1)
        let report = UpdateInstaller.lastFailure(config: f.config)
        XCTAssertNotNil(report)

        runtime.parentIsRunning = { _ in false }
        ticks = 0
        var stopped = false
        runtime.launch = { app, _ in
            let newer = try UpdateBundle.Info(app).build == 2
            return .init(isRunning: { newer }, stop: { stopped = true })
        }
        XCTAssertThrowsError(try UpdateInstaller.install(attempt: prepared.attempt, parent: 42, config: f.config, runtime: runtime)) {
            XCTAssertEqual(($0 as? UpdateError)?.code, "start_timeout")
        }
        XCTAssertTrue(stopped)
        XCTAssertGreaterThanOrEqual(ticks, 60)
        XCTAssertEqual(try UpdateBundle.Info(f.app).build, 1)
    }

    func testPermissionDeniedAndSymlinkedReplacement() async throws {
        let f = try Fixture()
        let prepared = try await f.prepare()
        let parent = f.app.deletingLastPathComponent()
        XCTAssertEqual(chmod(parent.path, 0o500), 0)
        XCTAssertThrowsError(try UpdateInstaller.install(attempt: prepared.attempt, parent: 42, config: f.config, runtime: f.runtime())) {
            XCTAssertEqual(($0 as? UpdateError)?.code, "permissions")
        }
        XCTAssertEqual(chmod(parent.path, 0o700), 0)
        try FileManager.default.removeItem(at: prepared.newApp)
        try FileManager.default.createSymbolicLink(at: prepared.newApp, withDestinationURL: f.app)
        XCTAssertThrowsError(try UpdateInstaller.install(attempt: prepared.attempt, parent: 42, config: f.config, runtime: f.runtime())) {
            XCTAssertEqual(($0 as? UpdateError)?.code, "path")
        }
        XCTAssertEqual(try UpdateBundle.Info(f.app).build, 1)
    }

    func testHelperRechecksArchiveAndRecoversInterruptedSwap() async throws {
        let f = try Fixture()
        let prepared = try await f.prepare()
        let attempt = UpdatePaths.attempt(prepared.attempt, in: f.config.workDirectory)
        let archive = attempt.appendingPathComponent("update.zip")
        let valid = try Data(contentsOf: archive)
        var changed = valid
        changed[10] ^= 1
        try changed.write(to: archive)
        var runtime = f.runtime()
        runtime.launch = { app, _ in
            XCTAssertEqual(try UpdateBundle.Info(app).build, 1)
            return .init(isRunning: { false }, stop: {})
        }
        XCTAssertThrowsError(try UpdateInstaller.install(attempt: prepared.attempt, parent: 42, config: f.config, runtime: runtime)) {
            XCTAssertEqual(($0 as? UpdateError)?.code, "hash")
        }
        try valid.write(to: archive)
        var exchanges = 0
        runtime.swap = { a, b in
            exchanges += 1
            if exchanges == 1 { try UpdatePaths.swap(a, b) }
            throw UpdateError(code: "interrupted", message: "Помощник прерван")
        }
        // Первый обмен случился, но помощник не смог сделать обратный обмен.
        XCTAssertThrowsError(try UpdateInstaller.install(attempt: prepared.attempt, parent: 42, config: f.config, runtime: runtime))
        XCTAssertEqual(try UpdateBundle.Info(f.app).build, 2)
        XCTAssertEqual(try UpdateBundle.Info(prepared.newApp).build, 1)
        try UpdateInstaller.clean(config: f.config, runtime: f.runtime())
        XCTAssertEqual(try UpdateBundle.Info(f.app).build, 1)
        XCTAssertTrue(try UpdateInstaller.isBlocked(2, config: f.config))
    }

    private func rejects(_ code: String, _ operation: () async throws -> Void,
                         file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Ожидалась ошибка \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? UpdateError)?.code, code, "\(error)", file: file, line: line)
        }
    }
}

private final class Fixture {
    let root: URL
    let feed: URL
    let app: URL
    let key = Curve25519.Signing.PrivateKey()
    let bundleID = "org.aozhiganov.callrecorder"
    var config: UpdateConfig { configuration(build: 1) }
    var updater: Updater { Updater(config: config) }

    init() throws {
        root = UpdatePaths.systemPath(FileManager.default.temporaryDirectory)
            .appendingPathComponent("UpdateKitTests-" + UUID().uuidString)
        feed = root.appendingPathComponent("feed", isDirectory: true)
        app = root.appendingPathComponent("installed/CallRecorder.app", isDirectory: true)
        try FileManager.default.createDirectory(at: feed, withIntermediateDirectories: true)
        _ = try makeApp(build: 1, parent: app.deletingLastPathComponent())
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func configuration(build: Int) -> UpdateConfig {
        UpdateConfig(feed: feed, keys: [key.publicKey.rawRepresentation], bundleID: bundleID, build: build,
                     version: "\(build).0.0", appURL: app, workDirectory: root.appendingPathComponent("updates"))
    }

    func makeApp(name: String = "CallRecorder.app", build: Int, id: String? = nil, version: String? = nil,
                 parent: URL? = nil, link: String? = nil, extra: [String: Any] = [:]) throws -> URL {
        let parent = parent ?? root.appendingPathComponent(UUID().uuidString)
        let app = parent.appendingPathComponent(name, isDirectory: true)
        let executables = app.appendingPathComponent("Contents/MacOS")
        let resources = app.appendingPathComponent("Contents/Resources")
        let files = FileManager.default
        try files.createDirectory(at: executables, withIntermediateDirectories: true)
        try files.createDirectory(at: resources, withIntermediateDirectories: true)
        try files.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executables.appendingPathComponent("CallRecorder"))
        try Data("signed resource".utf8).write(to: resources.appendingPathComponent("data.txt"))
        if let link {
            try files.createSymbolicLink(atPath: resources.appendingPathComponent("link").path, withDestinationPath: link)
        }
        var values: [String: Any] = [
            "CFBundleIdentifier": id ?? bundleID, "CFBundlePackageType": "APPL",
            "CFBundleVersion": String(build), "CFBundleShortVersionString": version ?? "\(build).0.0",
            "CFBundleExecutable": "CallRecorder",
        ]
        values.merge(extra) { _, value in value }
        let plist = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"))
        try tool("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        return app
    }

    func pack(_ app: URL, keepParent: Bool = true) throws -> URL {
        let zip = root.appendingPathComponent(UUID().uuidString + ".zip")
        try tool("/usr/bin/ditto", ["-c", "-k"] + (keepParent ? ["--keepParent"] : []) + [app.path, zip.path])
        return zip
    }

    func publish(data: Data = Data([0]), build: Int = 2, minOS: String = "14.0", id: String? = nil,
                 archiveName: String? = nil, size: Int64? = nil,
                 key: Curve25519.Signing.PrivateKey? = nil) throws -> UpdateManifest {
        let name = "CallRecorder-\(build).0.0-\(build).zip"
        let manifest = UpdateManifest(bundleID: id ?? bundleID, version: "\(build).0.0", build: build, minOS: minOS,
                                      archive: archiveName ?? name, size: size ?? Int64(data.count),
                                      sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                                      publishedAt: "2026-12-17T15:00:00Z", notes: "Обновление")
        let json = try JSONEncoder().encode(manifest)
        let signature = try (key ?? self.key).signature(for: json).base64EncodedData()
        try json.write(to: feed.appendingPathComponent("latest.json"))
        try signature.write(to: feed.appendingPathComponent("latest.json.sig"))
        try data.write(to: feed.appendingPathComponent(name))
        return manifest
    }

    func checked() async throws -> UpdateManifest {
        let result = try await updater.check()
        return try XCTUnwrap(result)
    }

    func prepare() async throws -> PreparedUpdate {
        _ = try publish(data: Data(contentsOf: pack(makeApp(build: 2))))
        let manifest = try await checked()
        return try await updater.prepare(manifest)
    }

    func runtime() -> UpdateInstaller.Runtime {
        .init(now: { 0 }, sleep: { _ in }, parentIsRunning: { _ in false },
              launch: { _, _ in
                  XCTFail("В этом тесте запуск приложения не ожидается")
                  return .init(isRunning: { false }, stop: {})
              }, allowTemporary: true)
    }

    private func tool(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError(code: "fixture", message: "\(executable) завершился с кодом \(process.terminationStatus)")
        }
    }
}
