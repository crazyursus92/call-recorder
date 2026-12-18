@testable import LLMKit
import SettingsBridge
import XCTest
@testable import AnalysisKit

final class AnalysisServiceTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        suite = "analysis-service-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    func testServicesMatchSettingsList() {
        XCTAssertEqual(AnalysisService.allCases.map(\.rawValue), AnalysisSettings.services.map(\.id))
        XCTAssertEqual(AnalysisService.allCases.filter(\.isCLI), [.claude, .chatGPT])
        for service in AnalysisService.allCases {
            XCTAssertFalse(service.unavailable.isEmpty)
            XCTAssertFalse(service.destination.isEmpty)
        }
    }

    func testProvidersTakeAddressModelAndKeyFromSettings() throws {
        let keys: @Sendable (String) -> String? = { ["anthropic-api": "sk-ant-test", "openai-api": "sk-test"][$0] }

        let local = try XCTUnwrap(AnalysisService.local.provider(defaults: defaults, key: keys) as? OllamaProvider)
        XCTAssertEqual(local.baseURL.absoluteString, AnalysisSettings.defaultOllamaURL)
        XCTAssertNil(local.model, "Пустая модель — первая установленная")
        defaults.set("http://mac-mini.local:11434/", forKey: AnalysisSettings.ollamaURLKey)
        defaults.set(" qwen2.5:14b ", forKey: AnalysisSettings.ollamaModelKey)
        let configured = try XCTUnwrap(AnalysisService.local.provider(defaults: defaults, key: keys) as? OllamaProvider)
        XCTAssertEqual(configured.baseURL.absoluteString, "http://mac-mini.local:11434")
        XCTAssertEqual(configured.model, "qwen2.5:14b")
        defaults.set("ftp://нет", forKey: AnalysisSettings.ollamaURLKey)
        XCTAssertEqual((AnalysisService.local.provider(defaults: defaults, key: keys) as? OllamaProvider)?.baseURL.absoluteString,
                       AnalysisSettings.defaultOllamaURL, "Неверный адрес заменяется адресом по умолчанию")

        let anthropic = try XCTUnwrap(AnalysisService.anthropicAPI.provider(defaults: defaults, key: keys) as? AnthropicAPIProvider)
        XCTAssertEqual(anthropic.apiKey, "sk-ant-test")
        XCTAssertEqual(anthropic.model, AnalysisSettings.defaultAnthropicModel)
        defaults.set("модель-а", forKey: AnalysisSettings.anthropicModelKey)
        XCTAssertEqual((AnalysisService.anthropicAPI.provider(defaults: defaults, key: keys) as? AnthropicAPIProvider)?.model, "модель-а")

        let openAI = try XCTUnwrap(AnalysisService.openAIAPI.provider(defaults: defaults, key: keys) as? OpenAIAPIProvider)
        XCTAssertEqual(openAI.apiKey, "sk-test")
        XCTAssertEqual(openAI.model, AnalysisSettings.defaultOpenAIModel)
    }

    func testAPIServiceIsReadyOnlyWithKey() async {
        let none: @Sendable (String) -> String? = { _ in nil }
        let some: @Sendable (String) -> String? = { $0 == "openai-api" ? "sk-test" : nil }
        let anthropicWithout = await AnalysisService.anthropicAPI.isInstalled(defaults: defaults, key: none)
        let openAIWith = await AnalysisService.openAIAPI.isInstalled(defaults: defaults, key: some)
        let anthropicWithOther = await AnalysisService.anthropicAPI.isInstalled(defaults: defaults, key: some)
        XCTAssertFalse(anthropicWithout)
        XCTAssertTrue(openAIWith)
        XCTAssertFalse(anthropicWithOther)
    }

    func testOllamaAddressRules() {
        XCTAssertEqual(AnalysisSettings.normalizedOllamaURL(""), AnalysisSettings.defaultOllamaURL)
        XCTAssertEqual(AnalysisSettings.normalizedOllamaURL(" http://127.0.0.1:11434/ "), "http://127.0.0.1:11434")
        XCTAssertEqual(AnalysisSettings.normalizedOllamaURL("https://ollama.example"), "https://ollama.example")
        XCTAssertNil(AnalysisSettings.normalizedOllamaURL("127.0.0.1:11434"))
        XCTAssertNil(AnalysisSettings.normalizedOllamaURL("file:///etc"))
        XCTAssertEqual(AnalysisSettings.keyAccount(for: "openai-api"), "openai-api")
        XCTAssertNil(AnalysisSettings.keyAccount(for: "ollama"))
    }
}
