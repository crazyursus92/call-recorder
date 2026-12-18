import Foundation

/// Ollama: локальный HTTP без выхода в сеть. Модель — из настроек или первая из /api/tags.
public struct OllamaProvider: LLMProvider {
    public let id = "ollama"
    public let displayName = "Ollama (локально)"
    public let baseURL: URL
    public let model: String?
    let session: URLSession

    public init(baseURL: URL = URL(string: "http://127.0.0.1:11434")!,
                model: String? = nil, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.model = model
        self.session = session
    }

    public func isAvailable() async -> Availability {
        do {
            let obj = try await getJSON(path: "/api/version", timeout: 5)
            return .found(path: baseURL.absoluteString, version: obj["version"] as? String)
        } catch {
            return .notFound(reason: "Ollama не запущена (\(baseURL.absoluteString)). Запустите «ollama serve».")
        }
    }

    public func run(prompt: String, input: URL, timeout: TimeInterval) async throws -> LLMResult {
        let chosen: String
        if let model {
            chosen = model
        } else {
            let tags = try await getJSON(path: "/api/tags", timeout: min(timeout, 15))
            guard let models = tags["models"] as? [[String: Any]],
                  let first = models.first?["name"] as? String else {
                throw LLMError.badOutput("в Ollama нет моделей — скачайте модель (ollama pull …)")
            }
            chosen = first
        }
        let transcript = try String(contentsOf: input, encoding: .utf8)
        let text = prompt + "\n\n" + transcript
        let body: [String: Any] = [
            "model": chosen,
            "prompt": text,
            "stream": false,
            // По умолчанию Ollama берёт короткое окно и молча обрезает длинную расшифровку.
            "options": ["num_ctx": Self.contextLength(for: text)],
        ]
        let start = Date()
        let obj = try await postJSON(path: "/api/generate", body: body, timeout: timeout)
        let duration = Date().timeIntervalSince(start)
        guard let text = obj["response"] as? String else {
            throw LLMError.badOutput("в ответе /api/generate нет поля response")
        }
        return LLMResult(text: text, provider: id, model: (obj["model"] as? String) ?? chosen, duration: duration)
    }

    /// Окно модели под текст: примерно токен на два символа и запас на ответ, от 8 до 64 тысяч токенов.
    static func contextLength(for text: String) -> Int {
        min(65_536, max(8_192, text.count / 2 + 4_096))
    }

    private func getJSON(path: String, timeout: TimeInterval) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.timeoutInterval = timeout
        return try await send(request)
    }

    private func postJSON(path: String, body: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw LLMError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.network("не HTTP-ответ")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.badOutput("ожидался JSON")
        }
        return obj
    }
}

/// Anthropic API по ключу (ключ передаётся параметром; Keychain — вне этого модуля).
public struct AnthropicAPIProvider: LLMProvider {
    public let id = "anthropic-api"
    public let displayName = "Anthropic API"
    public let baseURL: URL
    public let model: String
    let apiKey: String
    let session: URLSession

    public init(apiKey: String, model: String = "claude-sonnet-4-5",
                baseURL: URL = URL(string: "https://api.anthropic.com")!,
                session: URLSession = .shared) {
        self.apiKey = apiKey
        self.model = model
        self.baseURL = baseURL
        self.session = session
    }

    public func isAvailable() async -> Availability {
        if apiKey.isEmpty {
            return .notFound(reason: "Не задан ключ Anthropic API.")
        }
        return .found(path: baseURL.absoluteString, version: nil)
    }

    public func run(prompt: String, input: URL, timeout: TimeInterval) async throws -> LLMResult {
        guard !apiKey.isEmpty else { throw LLMError.missingKey }
        let transcript = try String(contentsOf: input, encoding: .utf8)
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 4096,
            "messages": [["role": "user", "content": prompt + "\n\n" + transcript]],
        ]
        var request = URLRequest(url: baseURL.appendingPathComponent("/v1/messages"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let start = Date()
        let obj = try await HTTPJSON.send(request, session: session)
        let duration = Date().timeIntervalSince(start)
        guard let content = obj["content"] as? [[String: Any]],
              let text = content.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
            throw LLMError.badOutput("в ответе Anthropic нет текстового блока")
        }
        return LLMResult(text: text, provider: id, model: (obj["model"] as? String) ?? model, duration: duration)
    }
}

/// OpenAI API по ключу.
public struct OpenAIAPIProvider: LLMProvider {
    public let id = "openai-api"
    public let displayName = "OpenAI API"
    public let baseURL: URL
    public let model: String
    let apiKey: String
    let session: URLSession

    public init(apiKey: String, model: String = "gpt-4o-mini",
                baseURL: URL = URL(string: "https://api.openai.com")!,
                session: URLSession = .shared) {
        self.apiKey = apiKey
        self.model = model
        self.baseURL = baseURL
        self.session = session
    }

    public func isAvailable() async -> Availability {
        if apiKey.isEmpty {
            return .notFound(reason: "Не задан ключ OpenAI API.")
        }
        return .found(path: baseURL.absoluteString, version: nil)
    }

    public func run(prompt: String, input: URL, timeout: TimeInterval) async throws -> LLMResult {
        guard !apiKey.isEmpty else { throw LLMError.missingKey }
        let transcript = try String(contentsOf: input, encoding: .utf8)
        let body: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": prompt + "\n\n" + transcript]],
        ]
        var request = URLRequest(url: baseURL.appendingPathComponent("/v1/chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let start = Date()
        let obj = try await HTTPJSON.send(request, session: session)
        let duration = Date().timeIntervalSince(start)
        guard let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String else {
            throw LLMError.badOutput("в ответе OpenAI нет choices[0].message.content")
        }
        return LLMResult(text: text, provider: id, model: (obj["model"] as? String) ?? model, duration: duration)
    }
}

/// Общий разбор JSON-ответов API.
enum HTTPJSON {
    static func send(_ request: URLRequest, session: URLSession) async throws -> [String: Any] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw LLMError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.network("не HTTP-ответ")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.http(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.badOutput("ожидался JSON")
        }
        return obj
    }
}
