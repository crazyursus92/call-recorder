import AppKit
import DetectKit

/// Выключенные пользовательские приложения остаются в списке, но не в allowedApps.
final class AutoRecordAppSelection {
    private let preferences: AppPreferences
    init(preferences: AppPreferences) { self.preferences = preferences }

    static func normalized(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap {
            let id = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !id.isEmpty && seen.insert(id).inserted ? id : nil
        }
    }

    var allowed: [String] { Self.normalized(AppSettings.allowedApps(in: preferences)) }
    var choices: [String] {
        Self.normalized(DetectorConfig.defaultAllowedApps
            + (preferences.stringArray(forKey: Keys.autoRecordAppChoices) ?? []) + allowed)
    }

    func setEnabled(_ enabled: Bool, id: String) {
        guard let id = Self.normalized([id]).first else { return }
        preferences.set(Self.normalized(choices + [id]), forKey: Keys.autoRecordAppChoices)
        preferences.set(enabled ? Self.normalized(allowed + [id]) : allowed.filter { $0 != id }, forKey: Keys.autoRecordApps)
    }

    func remove(id: String) {
        let id = id.lowercased()
        preferences.set(choices.filter { $0 != id }, forKey: Keys.autoRecordAppChoices)
        preferences.set(allowed.filter { $0 != id }, forKey: Keys.autoRecordApps)
    }

    @discardableResult
    func addApplication(at url: URL) throws -> String {
        guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url),
              let raw = bundle.bundleIdentifier, let id = Self.normalized([raw]).first else {
            throw NSError(domain: "CallRecorder.Settings", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "У выбранного приложения нет bundle ID."])
        }
        setEnabled(true, id: id)
        return id
    }
}

extension AutoRecordAppSelection {
    static func applicationName(_ id: String) -> String {
        switch id {
        case "ru.yandex.desktop.telemost": return "Яндекс Телемост"
        case "us.zoom.xos": return "Zoom"
        default:
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
            return FileManager.default.displayName(atPath: url.path)
        }
    }
}
