import Foundation

/// Claude Code CLI: разбор через подписку, расшифровка через stdin.
public struct ClaudeCodeProvider: LLMProvider {
    public let id = "claude-code"
    public let displayName = "Claude Code CLI"
    public let locator: CLILocator
    public let model: String?

    public init(locator: CLILocator = CLILocator(), model: String? = nil) {
        self.locator = locator
        self.model = model
    }

    public func isAvailable() async -> Availability {
        guard let path = await locator.locate("claude") else {
            return .notFound(reason: "Claude Code CLI не найден. Установите его или укажите путь в настройках.")
        }
        return .found(path: path, version: await locator.version(at: path))
    }

    public func run(prompt: String, input: URL, timeout: TimeInterval) async throws -> LLMResult {
        let path = try await locateCLI("claude", displayName: displayName, locator: locator)
        let directory = try makeWorkDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = try prepareTranscript(input, in: directory)
        var args = ["-p", "--output-format", "json", "--safe-mode", "--restricted",
                    "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
                    "--no-chrome", "--no-session-persistence", "--settings", #"{"disableAllHooks":true}"#]
        if let model { args += ["--model", model] }
        args += ["--", prompt]
        let start = Date()
        let out = try await CLIRunner.run(executable: path, arguments: args, stdin: transcript, timeout: timeout,
                                          environment: locator.processEnvironment(executable: path),
                                          currentDirectory: directory)
        let obj = jsonObject(out.stdout)
        let result = obj?["result"] as? String
        let isError = obj?["is_error"] as? Bool == true
        guard out.status == 0, !isError, let text = result,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let diagnostics = [
                String(decoding: out.stderr, as: UTF8.self),
                result ?? String(decoding: out.stdout, as: UTF8.self),
                (obj?["errors"] as? [String])?.joined(separator: "\n") ?? "",
            ]
            throw cliFailure(service: id, status: out.status, diagnostics: diagnostics,
                             outputError: "Claude Code не вернул результат разбора.")
        }
        let usage = obj?["modelUsage"] as? [String: Any]
        let usedModel = model ?? (obj?["model"] as? String) ?? usage?.keys.sorted().first
        return LLMResult(text: text, provider: id, model: usedModel, duration: Date().timeIntervalSince(start))
    }
}

/// Codex CLI: изолированный запуск, расшифровка в блоке stdin, итог в отдельном файле.
public struct CodexProvider: LLMProvider {
    public let id = "codex-cli"
    public let displayName = "Codex CLI"
    public let locator: CLILocator
    public let model: String?

    public init(locator: CLILocator = CLILocator(), model: String? = nil) {
        self.locator = locator
        self.model = model
    }

    public func isAvailable() async -> Availability {
        guard let path = await locator.locate("codex") else {
            return .notFound(reason: "Codex CLI не найден. Установите его или укажите путь в настройках.")
        }
        return .found(path: path, version: await locator.version(at: path))
    }

    public func run(prompt: String, input: URL, timeout: TimeInterval) async throws -> LLMResult {
        let path = try await locateCLI("codex", displayName: displayName, locator: locator)
        let directory = try makeWorkDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = locator.processEnvironment(executable: path)
        let start = Date()
        let disabled = try await Self.disabledFeatures(at: path, directory: directory,
                                                       environment: environment, timeout: min(timeout, 10))
        let transcript = try prepareTranscript(input, in: directory)
        let outFile = directory.appendingPathComponent("result.txt")
        var args = ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--ephemeral",
                    "--ignore-user-config", "--ignore-rules", "--color", "never", "--json",
                    "-c", #"web_search="disabled""#, "-c", #"approval_policy="never""#,
                    "-o", outFile.path]
        for feature in disabled { args += ["--disable", feature] }
        if let model { args += ["-m", model] }
        args += ["--", prompt]
        let remaining = timeout - Date().timeIntervalSince(start)
        guard remaining > 0 else { throw LLMError.timeout(timeout) }
        let out: CLIRunner.Output
        do {
            out = try await CLIRunner.run(executable: path, arguments: args, stdin: transcript, timeout: remaining,
                                          environment: environment, currentDirectory: directory)
        } catch LLMError.timeout {
            throw LLMError.timeout(timeout)
        }

        let events = out.stdout.split(separator: 0x0a).compactMap { jsonObject(Data($0)) }
        let errors = events.filter { event in
            let type = event["type"] as? String
            return type == "error" || type == "turn.failed" || event["is_error"] as? Bool == true
        }
        let completed = events.contains { $0["type"] as? String == "turn.completed" }
        let failed = errors.contains { $0["type"] as? String == "turn.failed" || $0["is_error"] as? Bool == true }
        let answer = try? String(contentsOf: outFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard out.status == 0, !failed, errors.isEmpty || completed, let answer, !answer.isEmpty else {
            let diagnostics = [String(decoding: out.stderr, as: UTF8.self)] + errors.map { event in
                let error = event["error"] as? [String: Any]
                return [event["message"], event["result"], error?["message"], error?["code"]]
                    .compactMap { $0 as? String }.joined(separator: "\n")
            }
            throw cliFailure(service: id, status: out.status,
                             diagnostics: errors.isEmpty ? diagnostics + [String(decoding: out.stdout, as: UTF8.self)]
                                                         : diagnostics,
                             outputError: "Codex не вернул результат разбора.")
        }
        return LLMResult(text: answer, provider: id, model: model, duration: Date().timeIntervalSince(start))
    }

    private static func disabledFeatures(at path: String, directory: URL, environment: [String: String],
                                         timeout: TimeInterval) async throws -> [String] {
        let failure = LLMError.notAvailable(
            "Не удалось проверить функции Codex CLI командой `codex features list`. Обновите Codex или проверьте путь в настройках.")
        let out: CLIRunner.Output
        do {
            out = try await CLIRunner.run(executable: path, arguments: ["features", "list"], stdin: nil,
                                          timeout: timeout, environment: environment, currentDirectory: directory)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw failure
        }
        guard out.status == 0, let list = String(data: out.stdout, encoding: .utf8) else { throw failure }
        let lines = list.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }
        guard !lines.isEmpty else { throw failure }
        var disabled = Set<String>()
        for line in lines {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, let name = fields.first,
                  name.range(of: #"^[a-z][a-z0-9_.]*$"#, options: .regularExpression) != nil,
                  fields.last == "true" || fields.last == "false" else { throw failure }
            if !fields.dropFirst().dropLast().contains("removed"), blocksFeature(String(name)) {
                disabled.insert(String(name))
            }
        }
        return disabled.sorted()
    }

    private static func blocksFeature(_ name: String) -> Bool {
        let prefixes = ["shell_", "unified_exec", "hook", "app_", "apps", "plugin", "remote_plugin",
                        "browser", "in_app_", "computer_use", "multi_agent", "subagent", "agent_message_board",
                        "runtime_agent", "image_generation", "defer_image_generation", "view_image", "web_search",
                        "standalone_web_search", "code_mode", "mcp_", "multi_environment", "enable_mcp",
                        "codex_apps", "connector_", "incremental_exec", "incremental_tools", "deferred_executor",
                        "executor_capability", "daemon_", "skill_mcp", "sleep_tool", "request_permissions_tool",
                        "tool_search", "tool_suggest", "network_proxy", "apply_patch", "js_repl", "pets",
                        "guardian_native_action", "external_agent_memory", "tool_call_mcp_"]
        let names: Set<String> = ["artifact", "memories", "undo", "search_tool", "enable_fanout", "worktrees",
                                  "workspace_dependencies", "send_async_message", "send_message_to_user_async",
                                  "default_mode_request_user_input", "multi_env_copy_file", "chronicle", "goals",
                                  "guardian_conversation_history_tools", "deferred_tool_world_state",
                                  "recommended_plugins", "catalog_apps_instructions"]
        return names.contains(name) || prefixes.contains(where: name.hasPrefix)
    }
}

private func locateCLI(_ name: String, displayName: String, locator: CLILocator) async throws -> String {
    let path = await locator.locate(name)
    try Task.checkCancellation()
    guard let path else { throw LLMError.notAvailable("\(displayName) не найден. Укажите путь в настройках.") }
    return path
}

private func makeWorkDirectory() throws -> URL {
    // mkdtemp создаёт уникальный каталог сразу с правами 0700.
    let template = FileManager.default.temporaryDirectory.appendingPathComponent("llmkit-XXXXXX").path
    var buffer = Array(template.utf8CString)
    guard mkdtemp(&buffer) != nil else {
        throw LLMError.notAvailable("Не удалось создать временную папку для разбора.")
    }
    return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
}

private func prepareTranscript(_ input: URL, in directory: URL) throws -> Data {
    guard let data = try? Data(contentsOf: input) else {
        throw LLMError.notAvailable("Не удалось прочитать расшифровку.")
    }
    let path = directory.appendingPathComponent("transcript.md").path
    guard FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]) else {
        throw LLMError.notAvailable("Не удалось подготовить расшифровку во временной папке.")
    }
    return data
}

private func jsonObject(_ data: Data) -> [String: Any]? {
    try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

private func cliFailure(service: String, status: Int32, diagnostics: [String], outputError: String) -> LLMError {
    let diagnostic = diagnostics.joined(separator: "\n").lowercased()
    let auth = ["not logged in", "not authenticated", "please log in", "please sign in", "login required",
                "authentication required", "authentication failed", "authentication_error", "please run /login",
                "run codex login", "run `codex login`", "invalid api key", "missing api key", "token_expired",
                "authentication token could not be refreshed", "unauthorized", "401 unauthorized", "войдите в аккаунт"]
    let quota = ["you've hit your limit", "you’ve hit your limit", "usage limit", "usage_limit_reached",
                 "usage_limit_exceeded", "subscription limit", "quota exceeded", "insufficient_quota", "out of credits",
                 "rate limit", "rate_limit_exceeded", "rate_limit_error", "too many requests", "лимит исчерпан"]
    if auth.contains(where: diagnostic.contains) { return .notLoggedIn(service: service) }
    if quota.contains(where: diagnostic.contains) { return .subscriptionLimit(service: service) }
    // Диагностика CLI может содержать промпт и расшифровку.
    return status == 0 ? .badOutput(outputError) : .processFailed(status: status, stderr: "")
}
