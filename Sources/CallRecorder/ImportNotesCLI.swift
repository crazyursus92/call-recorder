import Foundation
import NotesImport

/// `CallRecorder --import-notes <папка архива> [--owner "Имя, Name"] [--dry-run]`:
/// переносит встречи и людей из архива заметок Obsidian. С `--dry-run` только считает.
enum ImportNotesCLI {
    static let argument = "--import-notes"

    static func run(arguments: [String]) -> Int32 {
        guard arguments.count >= 2 else {
            print("Использование: CallRecorder --import-notes <папка архива> [--owner \"Имя, Name\"] [--dry-run]")
            return 64
        }
        let vault = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath, isDirectory: true)
        var owners = (AppSettings.defaults.string(forKey: Keys.speakerOwnNames) ?? "").split(separator: ",").map(String.init)
        if let index = arguments.firstIndex(of: "--owner"), index + 1 < arguments.count {
            owners = arguments[index + 1].split(separator: ",").map(String.init)
        }
        let dryRun = arguments.contains("--dry-run")
        let importer = NotesImporter(root: AppSettings.dataRoot, recordings: AppSettings.recordingsFolder(),
                                     otherFolders: AppSettings.previousRecordingsFolder().map { [$0] } ?? [],
                                     ownerNames: owners, dryRun: dryRun)
        do {
            let r = try importer.run(vault: vault)
            print(dryRun ? "Проверка без записи:" : "Перенесено:")
            print("  встреч: \(r.created.count), из них со звуком на этом Mac: \(r.withAudio.count)")
            print("  уже были с расшифровкой: \(r.skippedExisting.count), другие варианты расшифровки: \(r.skippedVariants)")
            print("  без ID записи: \(r.skippedUnknown.count), ошибок: \(r.failed.count)")
            print("  людей добавлено: \(r.peopleAdded), уже были: \(r.peopleKnown)")
            if !r.failed.isEmpty { print("  не удалось: " + r.failed.joined(separator: ", ")) }
            if !dryRun { ExtrasNotice.post() }
            return r.failed.isEmpty ? 0 : 1
        } catch {
            FileHandle.standardError.write(Data("Ошибка переноса: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}
