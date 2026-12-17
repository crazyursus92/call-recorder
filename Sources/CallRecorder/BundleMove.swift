import AppKit

/// Переезд с прежнего bundle id. Настройки macOS хранит по bundle id, поэтому при первом запуске копируем их.
/// Записи, модели и ключ S3 от него не зависят. Разрешения macOS перенести нельзя: система спросит их заново.
@MainActor
enum BundleMove {
    nonisolated static let oldID = "dev.local.CallRecorder"
    nonisolated static let newID = "org.aozhiganov.callrecorder"
    nonisolated static let doneKey = "movedFromOldBundle"

    /// Значения, которые пользователь уже задал в новой версии, не перезаписываются. Прежние настройки не удаляются.
    @discardableResult
    nonisolated static func copySettings(old: [String: Any]?, current: [String: Any], to preferences: AppPreferences) -> Int {
        guard current[doneKey] == nil else { return 0 }
        let missing = (old ?? [:]).filter { current[$0.key] == nil }
        for (key, value) in missing { preferences.set(value, forKey: key) }
        preferences.set(true, forKey: doneKey)
        return missing.count
    }

    /// Только настоящее приложение: тесты, диагностика и запуск с CALLRECORDER_HOME чужие настройки не читают.
    static func moveSettingsIfNeeded() {
        guard Bundle.main.bundleIdentifier == newID, !AppSettings.homeOverridden, !DiagnosticIsolation.isActive else { return }
        let defaults = UserDefaults.standard
        copySettings(old: defaults.persistentDomain(forName: oldID), current: defaults.persistentDomain(forName: newID) ?? [:],
                     to: defaults)
    }

    /// Две версии с одной папкой записей писали бы один звонок дважды. false — продолжать нельзя.
    static func closeOldApp() -> Bool {
        guard Bundle.main.bundleIdentifier == newID, !AppSettings.homeOverridden, !DiagnosticIsolation.isActive else { return true }
        func running() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: oldID).filter { !$0.isTerminated }
        }
        guard !running().isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = "Работает прежняя версия CallRecorder"
        alert.informativeText = "Вместе они записали бы один звонок дважды. Если сейчас идёт запись, прежняя версия сначала её сохранит."
        alert.addButton(withTitle: "Закрыть прежнюю")
        alert.addButton(withTitle: "Выйти")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        running().forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(60)
        while !running().isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
        guard !running().isEmpty else { return true }
        let failed = NSAlert()
        failed.messageText = "Прежняя версия не закрылась"
        failed.informativeText = "Закройте её через меню и откройте новую ещё раз."
        failed.runModal()
        return false
    }
}
