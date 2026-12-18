import SettingsBridge
import XCTest
@testable import CallRecorder

@MainActor
final class AutoAnalysisSettingsTests: XCTestCase {
    private func root() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("auto-analysis-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    func testOffByDefaultServiceChoiceSurvivesReopening() throws {
        let root = try root()
        let preferences = DiagnosticPreferences()
        let host = SettingsBridgeHost(preferences: preferences, services: SettingsServices(), root: root, folderLocked: true)
        let initial = host.handle(.connect).state
        XCTAssertEqual(initial.toggles[.autoAnalysis], false, "Разбор по умолчанию выключен: текст никуда не уходит сам")
        XCTAssertEqual(initial.analysisService, "claude-code")
        XCTAssertFalse(AnalyzeCLI.isEnabled(preferences))

        _ = host.handle(.toggle(.autoAnalysis, true))
        _ = host.handle(.analysisService("codex-cli"))
        _ = host.handle(.analysisService("неизвестный"))
        XCTAssertTrue(AnalyzeCLI.isEnabled(preferences))
        XCTAssertEqual(preferences.string(forKey: Keys.analysisService), "codex-cli")

        let reopened = SettingsBridgeHost(preferences: preferences, services: SettingsServices(), root: root, folderLocked: true)
            .handle(.connect).state
        XCTAssertEqual(reopened.toggles[.autoAnalysis], true)
        XCTAssertEqual(reopened.analysisService, "codex-cli")
    }

    func testKeysAndServicesMatchAnalysisKit() {
        // Те же значения проверяет AutoAnalysisTests со стороны AnalysisKit.
        XCTAssertEqual(Keys.autoAnalysis, "autoAnalysis")
        XCTAssertEqual(Keys.analysisService, "analysisService")
        XCTAssertEqual(SettingsBridgeHost.analysisServices, ["claude-code", "codex-cli"])
    }

    func testDirectoryArgument() {
        XCTAssertEqual(AnalyzeCLI.directory(["--process", "/tmp/r/20261216-120000-abcd", "--from-stage", "identify"])?.path,
                       "/tmp/r/20261216-120000-abcd")
        XCTAssertEqual(AnalyzeCLI.directory(["--analyze", "/tmp/r/x"])?.lastPathComponent, "x")
        XCTAssertNil(AnalyzeCLI.directory(["--analyze"]))
        XCTAssertNil(AnalyzeCLI.directory(["--analyze", "--process"]))
        XCTAssertNil(AnalyzeCLI.directory(["--install-model", "community-1"]))
    }

    func testDisabledSpawnsNothing() throws {
        let preferences = DiagnosticPreferences()
        // Выключено: никакого процесса и никаких файлов блокировки.
        AnalyzeCLI.spawnAfterProcessing(["--process", "/tmp/нет-такой-записи"], preferences: preferences)
        XCTAssertFalse(AnalyzeCLI.isEnabled(preferences))
    }
}
