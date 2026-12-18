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
        XCTAssertEqual(SettingsBridgeHost.analysisServices, ["claude-code", "codex-cli", "ollama", "anthropic-api", "openai-api"])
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

    func testLocalAndAPISettingsAndKeysInKeychainOnly() throws {
        let root = try root()
        let preferences = DiagnosticPreferences()
        var stored: [String: String] = [:]
        var services = SettingsServices()
        services.hasAnalysisKey = { stored[$0] != nil }
        services.saveAnalysisKey = { account, key in
            let trimmed = key.trimmingCharacters(in: .whitespaces)
            stored[account] = trimmed.isEmpty ? nil : trimmed
        }
        let host = SettingsBridgeHost(preferences: preferences, services: services, root: root, folderLocked: true)
        var state = host.handle(.connect).state
        XCTAssertEqual(state.analysisKeys, ["anthropic-api": false, "openai-api": false])

        state = host.handle(.analysisService("ollama")).state
        XCTAssertEqual(state.analysisService, "ollama")
        state = host.handle(.ollamaURL("127.0.0.1")).state
        XCTAssertEqual(state.analysisNotice?.isError, true, "Адрес без http:// — подсказка, текст в поле остаётся")
        XCTAssertEqual(state.ollamaURL, "127.0.0.1")
        state = host.handle(.ollamaURL("http://127.0.0.1:11434")).state
        XCTAssertNil(state.analysisNotice)
        _ = host.handle(.ollamaModel("qwen2.5:14b"))

        _ = host.handle(.analysisModel(service: "anthropic-api", model: "модель-а"))
        _ = host.handle(.analysisModel(service: "ollama", model: "не туда"))
        state = host.handle(.saveAnalysisKey(service: "anthropic-api", key: " sk-ant-выдуманный ")).state
        XCTAssertEqual(state.analysisKeys["anthropic-api"], true)
        XCTAssertEqual(state.analysisNotice?.text, "Ключ сохранён в Связке ключей.")
        _ = host.handle(.saveAnalysisKey(service: "ollama", key: "лишнее"))
        XCTAssertEqual(stored, ["anthropic-api": "sk-ant-выдуманный"], "Ключ уходит только в Связку ключей")
        for key in ["analysisService", "analysisOllamaURL", "analysisOllamaModel", "analysisAnthropicModel"] {
            XCTAssertFalse((preferences.string(forKey: key) ?? "").contains("sk-"), "Ключа нет в настройках: \(key)")
        }

        let reopened = SettingsBridgeHost(preferences: preferences, services: services, root: root, folderLocked: true)
            .handle(.connect).state
        XCTAssertEqual(reopened.analysisService, "ollama")
        XCTAssertEqual(reopened.ollamaURL, "http://127.0.0.1:11434")
        XCTAssertEqual(reopened.ollamaModel, "qwen2.5:14b")
        XCTAssertEqual(reopened.anthropicModel, "модель-а")
        XCTAssertEqual(reopened.openAIModel, "")
        XCTAssertEqual(reopened.analysisKeys["anthropic-api"], true)

        state = host.handle(.saveAnalysisKey(service: "anthropic-api", key: "")).state
        XCTAssertEqual(state.analysisKeys["anthropic-api"], false)
        XCTAssertEqual(state.analysisNotice?.text, "Ключ удалён.")
    }
}
