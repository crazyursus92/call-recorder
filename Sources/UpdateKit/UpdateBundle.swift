import Darwin
import Foundation
import Security

enum UpdateBundle {
    struct Info {
        let id: String
        let version: String
        let build: Int
        let executable: URL

        init(_ app: URL) throws {
            let plist = app.appendingPathComponent("Contents/Info.plist")
            try UpdatePaths.require(plist, type: S_IFREG)
            let data = try Data(contentsOf: plist)
            guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let id = values["CFBundleIdentifier"] as? String,
                  let version = values["CFBundleShortVersionString"] as? String,
                  let rawBuild = values["CFBundleVersion"] as? String, let build = Int(rawBuild), build > 0,
                  let name = values["CFBundleExecutable"] as? String, !name.isEmpty,
                  name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
                throw UpdateError(code: "bundle", message: "Не удалось прочитать данные приложения.")
            }
            let executable = app.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
            try UpdatePaths.require(executable, type: S_IFREG)
            self.id = id
            self.version = version
            self.build = build
            self.executable = executable
        }
    }

    static func unpack(_ archive: URL, into directory: URL) throws -> URL {
        // Один и тот же распаковщик читает список и записи ZIP. При извлечении tar
        // проверяет «..» и ссылки в пути. Метаданные AppleDouble отдельно не применяем.
        let source = try FileHandle(forReadingFrom: archive)
        defer { try? source.close() }
        guard try source.read(upToCount: 4) == Data([0x50, 0x4b, 0x03, 0x04]) else { throw archiveError }
        let listing = archive.deletingLastPathComponent().appendingPathComponent("entries-" + UUID().uuidString)
        let fd = open(listing.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UpdatePaths.writeError }
        let entries = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? entries.close()
            try? UpdatePaths.remove(listing)
        }
        let common = ["-f", archive.path]
        try run("/usr/bin/tar", ["-t"] + common, output: entries, error: archiveError)
        try entries.seek(toOffset: 0)
        var pending = Data()
        var containsApp = false
        while let chunk = try entries.read(upToCount: 65_536), !chunk.isEmpty {
            try Task.checkCancellation()
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 10) {
                guard let line = String(data: pending[..<newline], encoding: .utf8), !line.contains("\\") else {
                    throw archiveError
                }
                pending = Data(pending[pending.index(after: newline)...])
                let path = line.hasSuffix("/") ? line.dropLast() : line[...]
                let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                guard let first = parts.first, first == "CallRecorder.app" || first == "__MACOSX",
                      !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { throw archiveError }
                if first == "CallRecorder.app" { containsApp = true }
            }
            guard pending.count <= Int(PATH_MAX) * 4 else { throw archiveError }
        }
        guard pending.isEmpty, containsApp else { throw archiveError }

        try run("/usr/bin/tar", ["-x"] + common + ["-C", directory.path, "--no-mac-metadata", "--safe-writes",
                                                  "--no-same-owner", "--no-same-permissions",
                                                  "--exclude", "__MACOSX"], error: archiveError)
        let app = directory.appendingPathComponent("CallRecorder.app", isDirectory: true)
        let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard contents == ["CallRecorder.app"] else { throw archiveError }
        try UpdatePaths.require(app, type: S_IFDIR)
        try validateTree(app)
        return app
    }

    static func validateTree(_ app: URL) throws {
        var enumerationError: Error?
        guard let entries = FileManager.default.enumerator(at: app,
            includingPropertiesForKeys: nil, errorHandler: { _, error in enumerationError = error; return false }) else {
            throw archiveError
        }
        for case let entry as URL in entries {
            try Task.checkCancellation()
            let status = try UpdatePaths.status(entry)
            switch status.st_mode & S_IFMT {
            case S_IFDIR: break
            case S_IFREG:
                guard status.st_nlink == 1, status.st_mode & (S_ISUID | S_ISGID) == 0 else { throw archiveError }
            case S_IFLNK:
                entries.skipDescendants()
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: entry.path)
                try validateLink(target, from: entry.deletingLastPathComponent(), in: app)
            default: throw archiveError
            }
        }
        if let enumerationError { throw enumerationError }
    }

    // Проверяем каждый переход, включая переходы через промежуточную ссылку.
    private static func validateLink(_ target: String, from parent: URL, in app: URL) throws {
        var path = parent
        var parts = ArraySlice(target.split(separator: "/"))
        var hops = 0
        guard !target.hasPrefix("/"), !parts.isEmpty else { throw archiveError }
        while let part = parts.popFirst() {
            if part == "." { continue }
            if part == ".." {
                guard path.path != app.path else { throw archiveError }
                path.deleteLastPathComponent()
                continue
            }
            path.appendPathComponent(String(part))
            let status = try UpdatePaths.status(path)
            if status.st_mode & S_IFMT == S_IFLNK {
                let next = try FileManager.default.destinationOfSymbolicLink(atPath: path.path)
                hops += 1
                guard hops <= 40, !next.hasPrefix("/"), !next.isEmpty else { throw archiveError }
                path.deleteLastPathComponent()
                parts = ArraySlice(next.split(separator: "/") + parts)
            } else if !parts.isEmpty, status.st_mode & S_IFMT != S_IFDIR {
                throw archiveError
            }
        }
    }

    static func verify(_ app: URL, current: URL, manifest: UpdateManifest) throws -> Bool {
        let info = try Info(app)
        let old = try Info(current)
        guard old.id == manifest.bundleID, info.id == manifest.bundleID, info.version == manifest.version,
              info.build == manifest.build, old.build < info.build else {
            throw UpdateError(code: "bundle", message: "Версия, сборка или идентификатор приложения не совпадают с описанием обновления.")
        }
        try validateTree(app)
        let signatureError = UpdateError(code: "codesign", message: "Подпись приложения не прошла проверку.")
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], error: signatureError)
        let oldCode = try staticCode(current)
        if try isAdHoc(oldCode) { return true }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(oldCode, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(try staticCode(app), SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess else {
            throw UpdateError(code: "requirement", message: "Подпись новой версии не соответствует подписи текущего приложения.")
        }
        return false
    }

    static func isAdHoc(_ app: URL) throws -> Bool { try isAdHoc(staticCode(app)) }

    private static func staticCode(_ app: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateError(code: "codesign", message: "Не удалось прочитать подпись приложения.")
        }
        return code
    }

    private static func isAdHoc(_ code: SecStaticCode) throws -> Bool {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any], let flags = values[kSecCodeInfoFlags as String] as? NSNumber else {
            throw UpdateError(code: "codesign", message: "Не удалось прочитать подпись текущего приложения.")
        }
        return flags.uint32Value & SecCodeSignatureFlags.adhoc.rawValue != 0
    }

    static func run(_ tool: String, _ arguments: [String], output: FileHandle = .nullDevice,
                    error issue: UpdateError) throws {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw issue }
        while process.isRunning {
            if Task.isCancelled {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw issue }
    }

    private static let archiveError = UpdateError(code: "archive", message: "Архив должен содержать один CallRecorder.app без путей и ссылок наружу.")
}
