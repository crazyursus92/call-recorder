import Darwin
import XCTest
@testable import LLMKit

final class CLIProviderTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        super.setUp()
        dir = makeTempDir()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    // MARK: - Поиск CLI

    func testLocatorExplicitPathAndSearchDirectories() async throws {
        let fake = try makeFakeScript(dir: dir, name: "claude", body: "echo ok")
        let byExplicit = CLILocator(explicitPath: fake.path, searchDirectories: [])
        let found = await byExplicit.locate("claude")
        XCTAssertEqual(found, fake.path)

        let byDirectory = CLILocator(searchDirectories: [dir.path])
        let found2 = await byDirectory.locate("claude")
        XCTAssertEqual(found2, fake.path)

        let missing = CLILocator(searchDirectories: [],
                                 shellArguments: { ["-f", "-c", "command -v \($0)"] },
                                 environment: ["PATH": dir.path, "HOME": dir.path])
        let notFound = await missing.locate("llmkit-missing-xyz")
        XCTAssertNil(notFound)
    }

    func testLocatorViaShellWithControlledEnvironment() async throws {
        let fake = try makeFakeScript(dir: dir, name: "claude", body: "echo ok")
        // Не login-shell, а управляемый -c с подменённым PATH.
        // -f и HOME во временный каталог: zsh читает ~/.zshenv даже при -c
        // (без HOME берёт его из passwd) и примешивает реальные ~/.local/bin и др.
        let locator = CLILocator(searchDirectories: [],
                                 shellArguments: { ["-f", "-c", "command -v \($0)"] },
                                 environment: ["PATH": dir.path, "HOME": dir.path])
        let found = await locator.locate("claude")
        XCTAssertEqual(found, fake.path)
    }

    func testLocatorViaRealLoginShell() async throws {
        // Login shell (-lc) с системным профилем, но HOME во временном каталоге:
        // файлы запуска пользователя не влияют на поиск системного ls.
        let locator = CLILocator(searchDirectories: [],
                                 environment: ["HOME": dir.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        let found = await locator.locate("ls")
        XCTAssertEqual(found, "/bin/ls")
    }

    func testLocatorVersion() async throws {
        let fake = try makeFakeScript(dir: dir, name: "claude", body: "echo \"fake 1.2.3\"")
        let locator = CLILocator(explicitPath: fake.path)
        let version = await locator.version(at: fake.path)
        XCTAssertEqual(version, "fake 1.2.3")
    }

    // MARK: - Claude Code CLI

    private func fakeClaude() throws -> URL {
        try makeFakeScript(dir: dir, name: "claude", body: """
        if [[ "$1" == "--version" ]]; then echo "2.0.0 (fake)"; exit 0; fi
        \(captureLaunch)
        printf '{"type":"result","subtype":"success","is_error":false,"result":"ИТОГ","modelUsage":{"claude-test-model":{}}}'
        """)
    }

    private var captureLaunch: String {
        """
        printf '%s\\0' "$@" > "\(dir.path)/args"
        /usr/bin/env > "\(dir.path)/env"
        pwd -P > "\(dir.path)/cwd"
        /usr/bin/stat -f '%Lp' . transcript.md > "\(dir.path)/permissions"
        /bin/ls -A > "\(dir.path)/files"
        sibling-cli > "\(dir.path)/sibling"
        /bin/cat > "\(dir.path)/stdin"
        """
    }

    private func testLocator(for fake: URL) throws -> CLILocator {
        _ = try makeFakeScript(dir: dir, name: "sibling-cli", body: "echo found")
        return CLILocator(explicitPath: fake.path, searchDirectories: [], environment: [
            "HOME": dir.path, "PATH": "/bin", "LC_CTYPE": "UTF-8", "HTTPS_PROXY": "http://proxy.invalid",
            "CODEX_HOME": "\(dir.path)/codex-home", "CLAUDE_CONFIG_DIR": "\(dir.path)/claude-home",
            "ANTHROPIC_API_KEY": "fake-secret", "OPENAI_API_KEY": "fake-secret",
            "ANTHROPIC_AUTH_TOKEN": "fake-secret", "NODE_OPTIONS": "fake-secret",
        ])
    }

    private func captured(_ name: String) throws -> String {
        try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    private func assertLaunch(input: URL, prompt: String) throws -> [String] {
        let args = try captured("args").components(separatedBy: "\0").dropLast()
        XCTAssertEqual(args.suffix(2), ["--", prompt])
        XCTAssertFalse(args.contains { $0.contains("Обсудили план") })
        let env = try captured("env")
        XCTAssertFalse(env.contains("fake-secret"))
        for value in ["HOME=\(dir.path)", "PATH=\(dir.path):", "LC_CTYPE=UTF-8",
                      "HTTPS_PROXY=http://proxy.invalid", "CODEX_HOME=\(dir.path)/codex-home",
                      "CLAUDE_CONFIG_DIR=\(dir.path)/claude-home"] {
            XCTAssertTrue(env.contains(value), value)
        }
        XCTAssertEqual(try captured("sibling"), "found\n")
        XCTAssertEqual(try captured("stdin"), try String(contentsOf: input, encoding: .utf8))
        XCTAssertEqual(try captured("permissions"), "700\n600\n")
        XCTAssertEqual(try captured("files"), "transcript.md\n")
        try assertWorkDirectoryRemoved()
        return Array(args)
    }

    private func assertWorkDirectoryRemoved() throws {
        let cwd = try captured("cwd").trimmingCharacters(in: .newlines)
        XCTAssertTrue(URL(fileURLWithPath: cwd).lastPathComponent.hasPrefix("llmkit-"))
        XCTAssertNotEqual(cwd, dir.resolvingSymlinksInPath().path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cwd))
    }

    func testClaudeRunPassesTranscriptViaStdin() async throws {
        let fake = try fakeClaude()
        let transcript = try writeTranscript(dir: dir)
        let provider = ClaudeCodeProvider(locator: try testLocator(for: fake))
        let prompt = "-Сделай резюме"
        let result = try await provider.run(prompt: prompt, input: transcript, timeout: 15)
        XCTAssertEqual(result.provider, "claude-code")
        XCTAssertEqual(result.model, "claude-test-model")
        XCTAssertGreaterThan(result.duration, 0)
        XCTAssertEqual(result.text, "ИТОГ")
        let args = try assertLaunch(input: transcript, prompt: prompt)
        XCTAssertEqual(args, ["-p", "--output-format", "json", "--safe-mode", "--restricted",
                              "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
                              "--no-chrome", "--no-session-persistence", "--settings", #"{"disableAllHooks":true}"#,
                              "--", prompt])
    }

    func testClaudeAvailability() async throws {
        let fake = try fakeClaude()
        let provider = ClaudeCodeProvider(locator: CLILocator(explicitPath: fake.path))
        let availability = await provider.isAvailable()
        XCTAssertEqual(availability, .found(path: fake.path, version: "2.0.0 (fake)"))

        // shell заглушён, чтобы не искать реальный claude в login shell машины.
        let missing = ClaudeCodeProvider(locator: CLILocator(searchDirectories: [],
                                                           shellArguments: { _ in ["-f", "-c", "false"] }))
        if case .notFound = await missing.isAvailable() {} else {
            XCTFail("ожидался notFound")
        }
    }

    func testClaudeProcessFailure() async throws {
        let fake = try makeFakeScript(dir: dir, name: "claude", body: """
        pwd -P > "\(dir.path)/cwd"
        /bin/cat >&2
        printf '%s\\n' "$@" >&2
        exit 3
        """)
        let transcript = try writeTranscript(dir: dir)
        let provider = ClaudeCodeProvider(locator: CLILocator(explicitPath: fake.path))
        do {
            _ = try await provider.run(prompt: "скрытый промпт", input: transcript, timeout: 15)
            XCTFail("ожидалась ошибка процесса")
        } catch let e as LLMError {
            XCTAssertEqual(e, .processFailed(status: 3, stderr: ""))
            XCTAssertFalse(e.userMessage.contains("Обсудили план"))
            XCTAssertFalse(e.userMessage.contains("скрытый промпт"))
        }
        try assertWorkDirectoryRemoved()
    }

    func testClaudeBadOutputAndIsError() async throws {
        let transcript = try writeTranscript(dir: dir)
        let notJSON = try makeFakeScript(dir: dir, name: "claude", body: "echo \"не json\"")
        do {
            _ = try await ClaudeCodeProvider(locator: CLILocator(explicitPath: notJSON.path))
                .run(prompt: "p", input: transcript, timeout: 15)
            XCTFail("ожидался badOutput")
        } catch let e as LLMError {
            guard case .badOutput = e else { return XCTFail("не та ошибка: \(e)") }
        }
        let isError = try makeFakeScript(dir: dir, name: "claude", body: """
        cat > /dev/null
        printf '{"type":"result","is_error":true,"result":"лимит исчерпан"}'
        """)
        do {
            _ = try await ClaudeCodeProvider(locator: CLILocator(explicitPath: isError.path))
                .run(prompt: "p", input: transcript, timeout: 15)
            XCTFail("ожидалась ошибка лимита")
        } catch let e as LLMError {
            XCTAssertEqual(e, .subscriptionLimit(service: "claude-code"))
            XCTAssertTrue(e.userMessage.contains("Лимит"))
        }
    }

    // MARK: - Codex CLI

    private func fakeCodex() throws -> URL {
        try makeFakeScript(dir: dir, name: "codex", body: """
        if [[ "$1" == "--version" ]]; then echo "codex-cli 0.0.0 (fake)"; exit 0; fi
        if [[ "$1 $2" == "features list" ]]; then
          printf '%s\\n' 'hooks stable true' 'shell_tool stable true' 'unified_exec stable true' \
            'apps stable true' 'plugins stable true' 'browser_use stable false' 'browser_future under development true' \
            'computer_use stable true' 'multi_agent deprecated true' 'image_generation stable true' 'goals stable true' \
            'apply_patch_freeform removed false' 'auth_elicitation stable true' 'fast_mode stable true' \
            'guardianv3.shadow_enabled under development false' 'plugins.remote_sync stable true'
          exit 0
        fi
        \(captureLaunch)
        out=""
        prev=""
        for a in "$@"; do
          if [[ "$prev" == "-o" ]]; then out="$a"; fi
          prev="$a"
        done
        printf 'РЕЗЮМЕ' > "$out"
        echo "служебный лог codex"
        """)
    }

    func testCodexRunReadsLastMessageFile() async throws {
        let fake = try fakeCodex()
        let transcript = try writeTranscript(dir: dir)
        let provider = CodexProvider(locator: try testLocator(for: fake))
        let prompt = "Сделай резюме"
        let result = try await provider.run(prompt: prompt, input: transcript, timeout: 15)
        XCTAssertEqual(result.provider, "codex-cli")
        XCTAssertEqual(result.text, "РЕЗЮМЕ")
        let args = try assertLaunch(input: transcript, prompt: prompt)
        XCTAssertEqual(Array(args.prefix(12)), ["exec", "--skip-git-repo-check", "--sandbox", "read-only",
                                                 "--ephemeral", "--ignore-user-config", "--ignore-rules",
                                                 "--color", "never", "--json", "-c", #"web_search="disabled""#])
        let disabled = args.indices.dropLast().filter { args[$0] == "--disable" }.map { args[$0 + 1] }
        XCTAssertEqual(disabled, ["apps", "browser_future", "browser_use", "computer_use", "goals", "hooks",
                                  "image_generation", "multi_agent", "plugins", "plugins.remote_sync", "shell_tool",
                                  "unified_exec"])
    }

    func testCodexAvailability() async throws {
        let fake = try fakeCodex()
        let provider = CodexProvider(locator: CLILocator(explicitPath: fake.path))
        let availability = await provider.isAvailable()
        XCTAssertEqual(availability, .found(path: fake.path, version: "codex-cli 0.0.0 (fake)"))
    }

    func testCodexRefusesToRunWithoutValidFeatureList() async throws {
        let transcript = try writeTranscript(dir: dir)
        for reply in ["exit 2", "exit 0", "echo 'не список функций'"] {
            let fake = try makeFakeScript(dir: dir, name: "codex", body: """
            pwd -P > "\(dir.path)/cwd"
            if [[ "$1 $2" == "features list" ]]; then \(reply); exit; fi
            touch "\(dir.path)/executed"
            """)
            do {
                _ = try await CodexProvider(locator: CLILocator(explicitPath: fake.path))
                    .run(prompt: "p", input: transcript, timeout: 15)
                XCTFail("ожидалась ошибка проверки функций")
            } catch let error as LLMError {
                guard case .notAvailable = error else { return XCTFail("не та ошибка: \(error)") }
                XCTAssertTrue(error.userMessage.contains("codex features list"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("executed").path))
            try assertWorkDirectoryRemoved()
        }
    }

    func testCodexFailureDoesNotExposePromptOrTranscript() async throws {
        let transcript = try writeTranscript(dir: dir)
        let fake = try makeFakeScript(dir: dir, name: "codex", body: """
        if [[ "$1 $2" == 'features list' ]]; then echo 'shell_tool stable true'; exit 0; fi
        pwd -P > "\(dir.path)/cwd"
        /bin/cat >&2
        printf '%s\\n' "$@" >&2
        exit 1
        """)
        do {
            _ = try await CodexProvider(locator: CLILocator(explicitPath: fake.path))
                .run(prompt: "скрытый промпт", input: transcript, timeout: 15)
            XCTFail("ожидалась ошибка процесса")
        } catch let error as LLMError {
            XCTAssertEqual(error, .processFailed(status: 1, stderr: ""))
            XCTAssertFalse(error.userMessage.contains("Обсудили план"))
            XCTAssertFalse(error.userMessage.contains("скрытый промпт"))
        }
        try assertWorkDirectoryRemoved()
    }

    func testSubscriptionErrorsFromStderrAndJSON() async throws {
        let transcript = try writeTranscript(dir: dir)
        let claude = try makeFakeScript(dir: dir, name: "claude",
                                        body: #"echo 'Not logged in · Please run /login' >&2; exit 1"#)
        let features = "if [[ \"$1 $2\" == 'features list' ]]; then echo 'shell_tool stable true'; exit 0; fi\n"
        let codexAuth = try makeFakeScript(dir: dir, name: "codex-auth",
                                           body: features + #"echo '401 Unauthorized. Run codex login.' >&2; exit 1"#)
        let codexLimit = try makeFakeScript(dir: dir, name: "codex-limit", body: features + #"""
        echo '{"type":"turn.failed","error":{"code":"usage_limit_reached"}}'
        """#)
        let cases: [(any LLMProvider, LLMError, String)] = [
            (ClaudeCodeProvider(locator: CLILocator(explicitPath: claude.path)),
             .notLoggedIn(service: "claude-code"), "claude"),
            (CodexProvider(locator: CLILocator(explicitPath: codexAuth.path)),
             .notLoggedIn(service: "codex-cli"), "codex login"),
            (CodexProvider(locator: CLILocator(explicitPath: codexLimit.path)),
             .subscriptionLimit(service: "codex-cli"), "Лимит"),
        ]
        for (provider, expected, message) in cases {
            do {
                _ = try await provider.run(prompt: "p", input: transcript, timeout: 15)
                XCTFail("ожидалась ошибка \(expected)")
            } catch let error as LLMError {
                XCTAssertEqual(error, expected)
                XCTAssertTrue(error.userMessage.contains(message))
            }
        }
    }

    func testLargeTranscriptAndEarlyStdinClose() async throws {
        let transcript = try writeTranscript(dir: dir, text: String(repeating: "абв\n", count: 300_000))
        let fake = try makeFakeScript(dir: dir, name: "claude", body: """
        /usr/bin/cmp -s - transcript.md || exit 4
        printf '{"result":"получено"}'
        """)
        let provider = ClaudeCodeProvider(locator: CLILocator(explicitPath: fake.path))
        let result = try await provider.run(prompt: "p", input: transcript, timeout: 15)
        XCTAssertEqual(result.text, "получено")

        _ = try makeFakeScript(dir: dir, name: "claude", body: """
        exec 0<&-
        printf '{"result":"закрыто"}'
        """)
        let earlyClose = try await provider.run(prompt: "p", input: transcript, timeout: 15)
        XCTAssertEqual(earlyClose.text, "закрыто")
    }

    // MARK: - Тайм-аут и отмена

    private func providerWithChild(body: String) throws -> ClaudeCodeProvider {
        let fake = try makeFakeScript(dir: dir, name: "claude", body: """
        pwd -P > "\(dir.path)/cwd"
        trap '' HUP
        /bin/sleep 8 &
        printf '%s\\n' "$!" > "\(dir.path)/child"
        \(body)
        """)
        return ClaudeCodeProvider(locator: CLILocator(explicitPath: fake.path))
    }

    private func assertChildExited() async throws {
        let pid = try XCTUnwrap(pid_t(try captured("child").trimmingCharacters(in: .newlines)))
        let exited = await waitUntilLLM(timeout: 2) { kill(pid, 0) == -1 && errno == ESRCH }
        XCTAssertTrue(exited, "дочерний процесс \(pid) остался запущен")
        try assertWorkDirectoryRemoved()
    }

    func testSuccessfulRunKillsChildProcess() async throws {
        let transcript = try writeTranscript(dir: dir)
        let provider = try providerWithChild(body: #"printf '{"result":"готово"}'"#)
        let result = try await provider.run(prompt: "p", input: transcript, timeout: 15)
        XCTAssertEqual(result.text, "готово")
        try await assertChildExited()
    }

    func testTimeoutKillsChildProcess() async throws {
        let transcript = try writeTranscript(dir: dir)
        let provider = try providerWithChild(body: "wait")
        let start = Date()
        do {
            _ = try await provider.run(prompt: "p", input: transcript, timeout: 1)
            XCTFail("ожидался тайм-аут")
        } catch let e as LLMError {
            XCTAssertEqual(e, .timeout(1))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        try await assertChildExited()
    }

    func testCancellationKillsChildProcess() async throws {
        let transcript = try writeTranscript(dir: dir)
        let provider = try providerWithChild(body: "wait")
        let task = Task {
            try await provider.run(prompt: "p", input: transcript, timeout: 60)
        }
        let ready = await waitUntilLLM(timeout: 3) { (try? self.captured("child").hasSuffix("\n")) == true }
        XCTAssertTrue(ready)
        task.cancel()
        let start = Date()
        do {
            _ = try await task.value
            XCTFail("ожидалась отмена")
        } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        try await assertChildExited()
    }
}
