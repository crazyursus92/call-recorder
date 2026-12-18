import Foundation
import LLMKit
import SettingsBridge

/// Сервисы разбора: программы по подписке, локальная модель и API по ключу.
public enum AnalysisService: String, CaseIterable, Sendable {
    case claude = "claude-code"
    case chatGPT = "codex-cli"
    case local = "ollama"
    case anthropicAPI = "anthropic-api"
    case openAIAPI = "openai-api"

    /// Короткое название для окна и подписи результата.
    public var title: String {
        switch self {
        case .claude: return "Claude"
        case .chatGPT: return "ChatGPT"
        case .local: return "Локальная модель"
        case .anthropicAPI: return "Anthropic API"
        case .openAIAPI: return "OpenAI API"
        }
    }

    public var destination: String {
        switch self {
        case .claude: return "Текст расшифровки уйдёт в Claude (Anthropic)."
        case .chatGPT: return "Текст расшифровки уйдёт в ChatGPT (OpenAI)."
        case .local: return "Текст расшифровки обработает Ollama по адресу из настроек (по умолчанию на этом Mac)."
        case .anthropicAPI: return "Текст расшифровки уйдёт в Anthropic API по вашему ключу."
        case .openAIAPI: return "Текст расшифровки уйдёт в OpenAI API по вашему ключу."
        }
    }

    /// Почему сервис сейчас недоступен и что сделать.
    public var unavailable: String {
        switch self {
        case .claude: return "Программа Claude Code не найдена. Установите её и выполните в Терминале команду claude."
        case .chatGPT: return "Программа Codex не найдена. Установите её и выполните в Терминале команду codex login."
        case .local:
            return "Ollama не отвечает. Установите и запустите Ollama, скачайте модель (ollama pull …) и проверьте адрес в настройках: Расшифровка и модели → Разбор встреч."
        case .anthropicAPI, .openAIAPI:
            return "Не задан ключ \(title). Укажите его в настройках: Расшифровка и модели → Разбор встреч."
        }
    }

    public var isCLI: Bool { self == .claude || self == .chatGPT }

    private var command: String { self == .claude ? "claude" : "codex" }

    /// Свой путь к программе: UserDefaults `claudePath` или `codexPath`.
    private func locator(_ defaults: UserDefaults) -> CLILocator {
        CLILocator(explicitPath: defaults.string(forKey: command + "Path"))
    }

    private static func value(_ defaults: UserDefaults, _ key: String, _ fallback: String) -> String {
        let text = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? fallback : text
    }

    public func isInstalled(defaults: UserDefaults = .standard,
                            key: @Sendable (String) -> String? = AnalysisKeyStore.load) async -> Bool {
        switch self {
        case .claude, .chatGPT: return await locator(defaults).locate(command) != nil
        case .local:
            if case .found = await provider(defaults: defaults, key: key).isAvailable() { return true }
            return false
        case .anthropicAPI, .openAIAPI: return key(rawValue) != nil
        }
    }

    public func provider(defaults: UserDefaults = .standard,
                         key: @Sendable (String) -> String? = AnalysisKeyStore.load,
                         session: URLSession = .shared) -> any LLMProvider {
        switch self {
        case .claude: return ClaudeCodeProvider(locator: locator(defaults))
        case .chatGPT: return CodexProvider(locator: locator(defaults))
        case .local:
            let address = AnalysisSettings.normalizedOllamaURL(defaults.string(forKey: AnalysisSettings.ollamaURLKey) ?? "")
                ?? AnalysisSettings.defaultOllamaURL
            let model = defaults.string(forKey: AnalysisSettings.ollamaModelKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return OllamaProvider(baseURL: URL(string: address)!, model: model?.isEmpty == false ? model : nil, session: session)
        case .anthropicAPI:
            return AnthropicAPIProvider(apiKey: key(rawValue) ?? "",
                                        model: Self.value(defaults, AnalysisSettings.anthropicModelKey, AnalysisSettings.defaultAnthropicModel),
                                        session: session)
        case .openAIAPI:
            return OpenAIAPIProvider(apiKey: key(rawValue) ?? "",
                                     model: Self.value(defaults, AnalysisSettings.openAIModelKey, AnalysisSettings.defaultOpenAIModel),
                                     session: session)
        }
    }
}

public extension PromptTemplate {
    /// Короткое название для окна.
    var shortName: String { id == PromptTemplate.decisions.id ? "Решения и задачи" : name }
}
