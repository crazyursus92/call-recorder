import Foundation

/// Поиск CLI у GUI-приложения (без пользовательского PATH):
/// явный путь из настроек → известные каталоги → login shell (`zsh -lc 'command -v …'`).
public struct CLILocator: Sendable {
    public var explicitPath: String?
    public var searchDirectories: [String]
    public var shell: String
    public var shellArguments: @Sendable (String) -> [String]
    public var environment: [String: String]?

    public init(explicitPath: String? = nil,
                searchDirectories: [String] = CLILocator.defaultSearchDirectories,
                shell: String = "/bin/zsh",
                shellArguments: @escaping @Sendable (String) -> [String] = { ["-lc", "command -v -- \"$1\"", "llmkit", $0] },
                environment: [String: String]? = nil) {
        self.explicitPath = explicitPath
        self.searchDirectories = searchDirectories
        self.shell = shell
        self.shellArguments = shellArguments
        self.environment = environment
    }

    public static var defaultSearchDirectories: [String] {
        [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    }

    public func locate(_ name: String) async -> String? {
        if let p = explicitPath, isExecutableFile(p) { return URL(fileURLWithPath: p).standardizedFileURL.path }
        for dir in searchDirectories {
            let p = (dir as NSString).appendingPathComponent(name)
            if isExecutableFile(p) { return URL(fileURLWithPath: p).standardizedFileURL.path }
        }
        if let out = try? await CLIRunner.run(executable: shell, arguments: shellArguments(name),
                                             stdin: nil, timeout: 10, environment: processEnvironment()),
           out.status == 0,
           let path = String(data: out.stdout, encoding: .utf8)?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !path.isEmpty, isExecutableFile(path) {
            return path
        }
        return nil
    }

    public func version(at path: String) async -> String? {
        guard let out = try? await CLIRunner.run(executable: path, arguments: ["--version"],
                                                 stdin: nil, timeout: 10, environment: processEnvironment(executable: path)),
              out.status == 0 else { return nil }
        let text = String(data: out.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let firstLine = text.split(separator: "\n").first.map(String.init) ?? ""
        return firstLine.isEmpty ? nil : firstLine
    }

    public func processEnvironment() -> [String: String] {
        processEnvironment(executable: nil)
    }

    func processEnvironment(executable: String?) -> [String: String] {
        let allowed: Set<String> = ["HOME", "PATH", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG",
                                    "CODEX_HOME", "CLAUDE_CONFIG_DIR",
                                    "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                                    "http_proxy", "https_proxy", "all_proxy", "no_proxy"]
        var env = (environment ?? ProcessInfo.processInfo.environment)
            .filter { allowed.contains($0.key) || $0.key.hasPrefix("LC_") }
        var directories: [String] = []
        if let executable {
            let url = URL(fileURLWithPath: executable)
            directories = [url.deletingLastPathComponent().path,
                           url.resolvingSymlinksInPath().deletingLastPathComponent().path]
        }
        let base = env["PATH"]?.components(separatedBy: ":") ?? []
        directories += searchDirectories + base + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        env["PATH"] = directories.filter { $0.hasPrefix("/") && seen.insert($0).inserted }
            .joined(separator: ":")
        return env
    }

    private func isExecutableFile(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
            && !isDir.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }
}
