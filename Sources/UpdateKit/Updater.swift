import Foundation

public final class Updater {
    private let config: UpdateConfig
    private let session: URLSessionConfiguration

    public init(config: UpdateConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session.configuration
    }

    public var losesPermissions: Bool { (try? UpdateBundle.isAdHoc(config.appURL)) == true }

    public func check() async throws -> UpdateManifest? {
        try Task.checkCancellation()
        try UpdateInstaller.clean(config: config)
        let url = config.manifestURL
        let data = try await UpdateTransfer.fetch(url, using: session, limit: 1_048_576)
        let signature = try await UpdateTransfer.fetch(url.appendingPathExtension("sig"), using: session, limit: 1024)
        let manifest = try UpdateManifest.verified(data: data.data, signature: signature.data, keys: config.keys)
        try checkIdentity(manifest)
        guard manifest.build > config.build, manifest.supportsCurrentOS,
              try !UpdateInstaller.isBlocked(manifest.build, config: config) else { return nil }
        return manifest
    }

    public func prepare(_ manifest: UpdateManifest, progress: @escaping (Double) -> Void = { _ in }) async throws -> PreparedUpdate {
        try Task.checkCancellation()
        guard let proof = manifest.proof else {
            throw UpdateError(code: "signature", message: "Для установки нужно проверенное описание обновления.")
        }
        let manifest = try UpdateManifest.verified(data: proof.data, signature: proof.signature, keys: config.keys)
        try checkIdentity(manifest)
        guard manifest.build > config.build, manifest.supportsCurrentOS,
              try !UpdateInstaller.isBlocked(manifest.build, config: config) else {
            throw UpdateError(code: "ineligible", message: "Эта сборка не подходит для установки.")
        }

        let work = config.workDirectory
        try UpdatePaths.work(work)
        try UpdatePaths.location(config.appURL, work: work, allowTemporary: true)
        let workspaceLock = try UpdateInstaller.lock(in: work)
        defer { withExtendedLifetime(workspaceLock) {} }
        let attempt = UUID()
        let directory = UpdatePaths.attempt(attempt, in: work)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var ready = false
        defer { if !ready { try? UpdatePaths.remove(directory) } }
        let lease = try UpdatePaths.locked(directory.appendingPathComponent("lease"))
        let archive = directory.appendingPathComponent("update.zip")
        guard FileManager.default.createFile(atPath: archive.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw UpdatePaths.writeError
        }
        let file = try FileHandle(forWritingTo: archive)
        defer { try? file.close() }
        let url = config.manifestURL.deletingLastPathComponent().appendingPathComponent(manifest.archive)
        let result = try await UpdateTransfer.fetch(url, using: session, limit: manifest.size, file: file, progress: progress)
        guard result.sha256 == manifest.sha256.lowercased() else {
            throw UpdateError(code: "hash", message: "Контрольная сумма архива не совпадает с описанием обновления.")
        }
        try file.synchronize()
        let newApp = try Self.unpack(archive, in: directory)
        let losesPermissions = try UpdateBundle.verify(newApp, current: config.appURL, manifest: manifest)
        try Task.checkCancellation()
        try UpdatePaths.writeJSON(proof, to: directory.appendingPathComponent("proof.json"))
        ready = true
        return PreparedUpdate(manifest: manifest, newApp: newApp, currentApp: config.appURL,
                              losesPermissions: losesPermissions, attempt: attempt, lease: lease)
    }

    static func unpack(_ archive: URL, in directory: URL) throws -> URL {
        let extraction = directory.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: extraction, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return try UpdateBundle.unpack(archive, into: extraction)
    }

    private func checkIdentity(_ manifest: UpdateManifest) throws {
        guard manifest.bundleID == config.bundleID else {
            throw UpdateError(code: "bundle_id", message: "Обновление предназначено для другого приложения.")
        }
    }
}
