import XCTest
@testable import LLMKit

final class HTTPProviderTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        super.setUp()
        dir = makeTempDir()
        LLMStubProtocol.handler = nil
    }

    override func tearDown() {
        LLMStubProtocol.handler = nil
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func json(_ obj: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: obj)
    }

    // MARK: - Ollama

    func testOllamaAvailabilityAndRun() async throws {
        let transcript = try writeTranscript(dir: dir)
        var generateBody: [String: Any]?
        LLMStubProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/api/version" {
                return .init(body: self.json(["version": "0.20.4"]))
            }
            if path == "/api/tags" {
                return .init(body: self.json(["models": [["name": "llama3:8b"], ["name": "qwen2:7b"]]]))
            }
            if path == "/api/generate" {
                generateBody = try? JSONSerialization.jsonObject(with: stubBody(request)) as? [String: Any]
                return .init(body: self.json(["response": "локальный ответ", "model": "llama3:8b"]))
            }
            return .init(status: 404, body: Data())
        }
        let provider = OllamaProvider(session: LLMStubProtocol.makeSession())
        let availability = await provider.isAvailable()
        XCTAssertEqual(availability, .found(path: "http://127.0.0.1:11434", version: "0.20.4"))

        let result = try await provider.run(prompt: "Сделай резюме", input: transcript, timeout: 15)
        XCTAssertEqual(result.text, "локальный ответ")
        XCTAssertEqual(result.provider, "ollama")
        XCTAssertEqual(result.model, "llama3:8b")
        // Модель выбрана первая из /api/tags, stream=false, расшифровка в prompt.
        XCTAssertEqual(generateBody?["model"] as? String, "llama3:8b")
        XCTAssertEqual(generateBody?["stream"] as? Bool, false)
        XCTAssertEqual((generateBody?["options"] as? [String: Any])?["num_ctx"] as? Int, 8_192)
        let prompt = generateBody?["prompt"] as? String ?? ""
        XCTAssertTrue(prompt.contains("Сделай резюме"))
        XCTAssertTrue(prompt.contains("Обсудили план"))
    }

    func testOllamaExplicitModelAndNoModels() async throws {
        let transcript = try writeTranscript(dir: dir)
        var generateBody: [String: Any]?
        LLMStubProtocol.handler = { request in
            if request.url?.path == "/api/generate" {
                generateBody = try? JSONSerialization.jsonObject(with: stubBody(request)) as? [String: Any]
                return .init(body: self.json(["response": "ок"]))
            }
            return .init(body: self.json(["models": []]))
        }
        let explicit = OllamaProvider(model: "mistral:7b", session: LLMStubProtocol.makeSession())
        _ = try await explicit.run(prompt: "p", input: transcript, timeout: 15)
        XCTAssertEqual(generateBody?["model"] as? String, "mistral:7b")

        let noModels = OllamaProvider(session: LLMStubProtocol.makeSession())
        do {
            _ = try await noModels.run(prompt: "p", input: transcript, timeout: 15)
            XCTFail("ожидалась ошибка отсутствия моделей")
        } catch let e as LLMError {
            guard case .badOutput = e else { return XCTFail("не та ошибка: \(e)") }
        }
    }

    func testOllamaServerDown() async throws {
        let transcript = try writeTranscript(dir: dir)
        LLMStubProtocol.handler = { _ in .init(error: URLError(.cannotConnectToHost)) }
        let provider = OllamaProvider(session: LLMStubProtocol.makeSession())
        if case .notFound = await provider.isAvailable() {} else {
            XCTFail("ожидался notFound")
        }
        do {
            _ = try await provider.run(prompt: "p", input: transcript, timeout: 15)
            XCTFail("ожидалась сетевая ошибка")
        } catch let e as LLMError {
            guard case .network = e else { return XCTFail("не та ошибка: \(e)") }
        }
    }

    // MARK: - Anthropic API

    func testAnthropicRun() async throws {
        let transcript = try writeTranscript(dir: dir)
        var seen: URLRequest?
        var body: [String: Any]?
        LLMStubProtocol.handler = { request in
            seen = request
            body = try? JSONSerialization.jsonObject(with: stubBody(request)) as? [String: Any]
            return .init(body: self.json([
                "content": [["type": "text", "text": "ответ anthropic"]],
                "model": "claude-sonnet-4-5",
            ]))
        }
        let provider = AnthropicAPIProvider(apiKey: "test-key", session: LLMStubProtocol.makeSession())
        let availability = await provider.isAvailable()
        XCTAssertEqual(availability, .found(path: "https://api.anthropic.com", version: nil))
        let result = try await provider.run(prompt: "Сделай резюме", input: transcript, timeout: 15)
        XCTAssertEqual(result.text, "ответ anthropic")
        XCTAssertEqual(result.provider, "anthropic-api")
        XCTAssertEqual(result.model, "claude-sonnet-4-5")
        XCTAssertEqual(seen?.url?.path, "/v1/messages")
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
        XCTAssertEqual(body?["model"] as? String, "claude-sonnet-4-5")
        XCTAssertEqual(body?["max_tokens"] as? Int, 4096)
        let messages = body?["messages"] as? [[String: Any]]
        let content = messages?.first?["content"] as? String ?? ""
        XCTAssertTrue(content.contains("Обсудили план"))
    }

    func testAnthropicErrors() async throws {
        let transcript = try writeTranscript(dir: dir)
        let noKey = AnthropicAPIProvider(apiKey: "", session: LLMStubProtocol.makeSession())
        if case .notFound = await noKey.isAvailable() {} else { XCTFail("ожидался notFound") }
        do {
            _ = try await noKey.run(prompt: "p", input: transcript, timeout: 15)
            XCTFail("ожидался missingKey")
        } catch let e as LLMError {
            XCTAssertEqual(e, .missingKey)
        }

        LLMStubProtocol.handler = { _ in .init(status: 401, body: Data("{\"error\":\"bad key\"}".utf8)) }
        let provider = AnthropicAPIProvider(apiKey: "bad", session: LLMStubProtocol.makeSession())
        do {
            _ = try await provider.run(prompt: "p", input: transcript, timeout: 15)
            XCTFail("ожидалась http-ошибка")
        } catch let e as LLMError {
            guard case .http(let status, _) = e else { return XCTFail("не та ошибка: \(e)") }
            XCTAssertEqual(status, 401)
        }
    }

    // MARK: - OpenAI API

    func testOpenAIRun() async throws {
        let transcript = try writeTranscript(dir: dir)
        var seen: URLRequest?
        var body: [String: Any]?
        LLMStubProtocol.handler = { request in
            seen = request
            body = try? JSONSerialization.jsonObject(with: stubBody(request)) as? [String: Any]
            return .init(body: self.json([
                "choices": [["message": ["role": "assistant", "content": "ответ openai"]]],
                "model": "gpt-4o-mini-2024",
            ]))
        }
        let provider = OpenAIAPIProvider(apiKey: "test-key", session: LLMStubProtocol.makeSession())
        let availability = await provider.isAvailable()
        XCTAssertEqual(availability, .found(path: "https://api.openai.com", version: nil))
        let result = try await provider.run(prompt: "Сделай резюме", input: transcript, timeout: 15)
        XCTAssertEqual(result.text, "ответ openai")
        XCTAssertEqual(result.provider, "openai-api")
        XCTAssertEqual(result.model, "gpt-4o-mini-2024")
        XCTAssertEqual(seen?.url?.path, "/v1/chat/completions")
        XCTAssertEqual(seen?.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertEqual(body?["model"] as? String, "gpt-4o-mini")
        let messages = body?["messages"] as? [[String: Any]]
        let content = messages?.first?["content"] as? String ?? ""
        XCTAssertTrue(content.contains("Обсудили план"))
    }

    func testOpenAIMissingKey() async throws {
        let transcript = try writeTranscript(dir: dir)
        let provider = OpenAIAPIProvider(apiKey: "", session: LLMStubProtocol.makeSession())
        if case .notFound = await provider.isAvailable() {} else { XCTFail("ожидался notFound") }
        do {
            _ = try await provider.run(prompt: "p", input: transcript, timeout: 15)
            XCTFail("ожидался missingKey")
        } catch let e as LLMError {
            XCTAssertEqual(e, .missingKey)
        }
    }

    func testOllamaContextGrowsWithLongTranscriptsAndIsCapped() {
        XCTAssertEqual(OllamaProvider.contextLength(for: "коротко"), 8_192)
        XCTAssertEqual(OllamaProvider.contextLength(for: String(repeating: "а", count: 40_000)), 24_096)
        XCTAssertEqual(OllamaProvider.contextLength(for: String(repeating: "а", count: 1_000_000)), 65_536)
    }
}
