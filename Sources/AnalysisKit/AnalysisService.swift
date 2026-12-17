import Foundation
import LLMKit

/// Сервисы разбора, доступные в окне. Только по подписке, без API-ключей.
public enum AnalysisService: String, CaseIterable, Sendable {
    case claude = "claude-code"
    case chatGPT = "codex-cli"

    public var title: String { self == .claude ? "Claude" : "ChatGPT" }

    public var destination: String {
        self == .claude ? "Текст расшифровки уйдёт в Claude (Anthropic)." : "Текст расшифровки уйдёт в ChatGPT (OpenAI)."
    }

    public var missingCLI: String {
        self == .claude
            ? "Программа Claude Code не найдена. Установите её и выполните в Терминале команду claude."
            : "Программа Codex не найдена. Установите её и выполните в Терминале команду codex login."
    }

    private var command: String { self == .claude ? "claude" : "codex" }

    /// Свой путь к программе: UserDefaults `claudePath` или `codexPath`.
    private func locator(_ defaults: UserDefaults) -> CLILocator {
        CLILocator(explicitPath: defaults.string(forKey: command + "Path"))
    }

    public func isInstalled(defaults: UserDefaults = .standard) async -> Bool {
        await locator(defaults).locate(command) != nil
    }

    public func provider(defaults: UserDefaults = .standard) -> any LLMProvider {
        switch self {
        case .claude: return ClaudeCodeProvider(locator: locator(defaults))
        case .chatGPT: return CodexProvider(locator: locator(defaults))
        }
    }
}

public extension PromptTemplate {
    /// Короткое название для окна.
    var shortName: String { id == PromptTemplate.decisions.id ? "Решения и задачи" : name }
}
