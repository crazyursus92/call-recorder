import Foundation
import UploadKit
import VoiceBank

extension Notification.Name {
    /// Люди, голоса или расшифровки изменились в другом процессе: пора отправить копию в S3.
    static let extrasChanged = DiagnosticIsolation.notification("org.aozhiganov.callrecorder.extras.changed")
}

enum ExtrasNotice {
    static func post() {
        DistributedNotificationCenter.default().postNotificationName(.extrasChanged, object: nil, userInfo: nil,
                                                                     deliverImmediately: true)
    }
}

/// Файлы людей и отправка в S3 всего, кроме звука (расшифровки, карточки, зашифрованные голоса).
enum AppExtras {
    static var folders: [URL] {
        [AppSettings.recordingsFolder()] + (AppSettings.previousRecordingsFolder().map { [$0] } ?? [])
    }

    static func make(provider: ConfigProvider?) -> ExtrasSync {
        let root = AppSettings.dataRoot
        return ExtrasSync(
            root: root,
            folders: { AppExtras.folders },
            config: { AppSettings.s3UploadEnabled() ? provider?.current() : nil },
            // Ключ создаётся при первой отправке голосов; его копию человек берёт кнопкой в настройках.
            backupKey: { try? BackupKeyStore.loadOrCreate() },
            voices: { try? VoiceBank(root: root).backupData() })
    }

    /// Карточки людей по банку голосов (при запуске: люди могли появиться до этой версии).
    static func refreshPeople() {
        _ = try? PeopleFiles(root: AppSettings.dataRoot, recordingFolders: folders).sync()
    }
}
