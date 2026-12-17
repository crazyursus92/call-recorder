import SettingsBridge

extension UpdateStatus {
    var settingsUpdate: SettingsUpdate {
        var result = SettingsUpdate()
        result.enabled = phase != .disabled
        result.version = version.isEmpty ? "" : "\(version) (сборка \(build))"
        result.lastCheck = lastCheck
        result.text = text
        result.newVersion = result.enabled ? newVersion : nil
        result.notes = result.newVersion == nil ? "" : notes
        if result.newVersion != nil, losesPermissions {
            result.warning = "Приложение подписано временной подписью: после обновления macOS посчитает его новым. "
                + "Микрофон, системный звук, запись экрана и «Универсальный доступ» придётся разрешить заново."
        }
        result.error = error
        result.busy = isBusy
        result.canInstall = canInstall
        return result
    }
}
