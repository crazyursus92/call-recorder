import AppKit
import UniformTypeIdentifiers
import UploadKit
import VoiceBank

/// Восстановление людей и голосов из зашифрованной копии (people/voices.sqlite.enc, скачанной из S3).
/// Ключ S3 у приложения только на запись, поэтому файл человек скачивает сам.
@MainActor
enum VoiceRestore {
    static func interactive(root: URL) throws -> String? {
        let panel = NSOpenPanel()
        panel.title = "Копия людей и голосов"
        panel.message = "Выберите файл voices.sqlite.enc, скачанный из S3 (папка people)."
        panel.prompt = "Восстановить"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let sealed = try Data(contentsOf: url)

        var key = BackupKeyStore.load()
        var plain = key.flatMap { try? BackupCrypto.open(sealed, key: $0) }
        if plain == nil {
            guard let text = askKey() else { return nil }
            let typed = try BackupCrypto.key(fromText: text)
            plain = try BackupCrypto.open(sealed, key: typed)
            key = typed
        }
        guard let plain, let key else { return nil }

        let bank = VoiceBank(root: root)
        let current = (try? bank.list().count) ?? 0
        if current > 0 {
            let alert = NSAlert()
            alert.messageText = "Заменить людей на этом Mac?"
            alert.informativeText = "Сейчас в банке людей: \(current). Прежняя база останется рядом с новой отдельным файлом."
            alert.addButton(withTitle: "Заменить")
            alert.addButton(withTitle: "Отмена")
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        }
        try bank.restore(plain, replace: true)
        // Дальше копии шифруются тем же ключом, чтобы старые и новые открывались одним.
        try BackupKeyStore.save(key)
        let count = try PeopleFiles(root: root, recordingFolders: AppExtras.folders).sync()
        ExtrasNotice.post()
        return "Восстановлено людей: \(count)."
    }

    private static func askKey() -> String? {
        let alert = NSAlert()
        alert.messageText = "Ключ резервной копии"
        alert.informativeText = "Вставьте ключ из менеджера паролей (начинается с «crvb1-»)."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Открыть")
        alert.addButton(withTitle: "Отмена")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }
}
