import Foundation

/// Доступность провайдера: найден (путь/версия) или не найден (причина по-русски).
public enum Availability: Sendable, Equatable {
    case found(path: String, version: String?)
    case notFound(reason: String)
}

/// Результат обработки расшифровки.
public struct LLMResult: Sendable, Equatable {
    public let text: String
    public let provider: String
    public let model: String?
    public let duration: TimeInterval

    public init(text: String, provider: String, model: String?, duration: TimeInterval) {
        self.text = text
        self.provider = provider
        self.model = model
        self.duration = duration
    }
}

public protocol LLMProvider: Sendable {
    var id: String { get }
    var displayName: String { get }
    func isAvailable() async -> Availability
    /// input — файл расшифровки; отмена через Task cancellation (процесс убивается).
    func run(prompt: String, input: URL, timeout: TimeInterval) async throws -> LLMResult
}

public enum LLMError: Error, Equatable {
    case notAvailable(String)
    case timeout(TimeInterval)
    case processFailed(status: Int32, stderr: String)
    case badOutput(String)
    case http(status: Int, body: String)
    case network(String)
    case missingKey
    case notLoggedIn(service: String)
    case subscriptionLimit(service: String)

    public var userMessage: String {
        switch self {
        case .notAvailable(let reason):
            return reason
        case .timeout(let seconds):
            return "Провайдер не ответил за \(Int(seconds)) с. Попробуйте ещё раз или выберите другого провайдера."
        case .processFailed(let status, _):
            return "CLI завершился с кодом \(status)."
        case .badOutput(let detail):
            return "Не удалось разобрать ответ провайдера: \(detail)"
        case .http(let status, let body):
            return "Ошибка API (HTTP \(status)): \(String(body.prefix(300)))"
        case .network(let detail):
            return "Сеть недоступна: \(detail)"
        case .missingKey:
            return "Не задан API-ключ. Укажите ключ в настройках."
        case .notLoggedIn(let service):
            if service == "claude-code" {
                return "Требуется вход в Claude Code. Откройте Терминал и выполните `claude`, затем войдите в аккаунт."
            }
            return "Требуется вход в Codex. Откройте Терминал и выполните `codex login`."
        case .subscriptionLimit(let service):
            let name = service == "claude-code" ? "Claude" : "ChatGPT"
            return "Лимит подписки \(name) исчерпан. Дождитесь его обновления или выберите другой сервис."
        }
    }
}
