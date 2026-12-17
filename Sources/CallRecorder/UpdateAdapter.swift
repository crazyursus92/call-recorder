import Foundation
@preconcurrency import UpdateKit

/// Связка приложения с UpdateKit. Без адреса и ключа в Info.plist источника нет и в сеть за обновлениями не ходим.
@MainActor
struct AppUpdate {
    let config: UpdateConfig?
    let source: UpdateSource?
    let version: String
    let build: Int
    /// Временная подпись: после обновления разрешения macOS придётся выдать заново.
    let temporarySignature: Bool

    init(root: URL, bundle: Bundle = .main) {
        let config = UpdateConfig(bundle: bundle, root: root)
        let updater = config.map { Updater(config: $0) }
        self.config = config
        source = updater.map { KitUpdateSource($0) }
        temporarySignature = updater?.losesPermissions ?? false
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        build = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init) ?? 0
    }

    /// Подтвердить помощнику, что новая версия запустилась: иначе он вернёт прежнюю.
    func confirmStarted() {
        if let config { UpdateInstaller.confirmStarted(config: config) }
    }

    /// Причина отката; UpdateKit отдаёт её один раз.
    func lastFailure() -> String? { config.flatMap { UpdateInstaller.lastFailure(config: $0)?.message } }
}

@MainActor
private final class KitUpdateSource: UpdateSource {
    private let updater: Updater
    private var manifest: UpdateManifest?

    init(_ updater: Updater) { self.updater = updater }

    func check() async throws -> UpdateRelease? {
        manifest = try await updater.check()
        return manifest.map { UpdateRelease(version: $0.version, build: $0.build, notes: $0.notes) }
    }

    func prepare(_ release: UpdateRelease, progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedRelease {
        guard let manifest, manifest.build == release.build else {
            throw UpdateError(code: "stale", message: "Проверьте обновления ещё раз.")
        }
        let prepared = try await updater.prepare(manifest, progress: progress)
        return PreparedRelease(build: release.build, losesPermissions: prepared.losesPermissions) {
            try UpdateInstaller.launchHelper(prepared)
        }
    }
}
