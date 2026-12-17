import Foundation
import os
import ProcessingLock

/// Перенос каталогов записей из прежней папки в новую — только по явной команде пользователя.
/// Каталог переносится целиком (rename на том же томе, копирование + удаление между томами).
/// Идущая запись и сохраняемые записи не трогаются; очередь выгрузки получает новый путь.
enum RecordingMigration {
    struct Report: Equatable {
        var moved: [String] = []
        /// Пропущено сейчас: запись выгружается или обрабатывается.
        var busy: [String] = []
        /// В новой папке уже есть каталог с таким именем.
        var conflicts: [String] = []
        var failed: [String] = []
        /// Пропущено: идёт запись или сохранение.
        var active: [String] = []

        var left: Int { busy.count + conflicts.count + failed.count + active.count }

        var summary: String {
            var parts = ["Перенесено записей: \(moved.count)"]
            if !active.isEmpty { parts.append("пропущено (идёт запись или сохранение): \(active.count)") }
            if !busy.isEmpty { parts.append("пропущено (идёт выгрузка или обработка): \(busy.count)") }
            if !conflicts.isEmpty { parts.append("уже есть в новой папке: \(conflicts.count)") }
            if !failed.isEmpty { parts.append("ошибки: \(failed.count)") }
            return parts.joined(separator: "; ") + "."
        }
    }

    static let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "store")

    /// Каталоги записей в папке: обычные каталоги (не ссылки) с именем вида recording_id — чужие папки не трогаем.
    static func candidates(in folder: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                  options: [.skipsHiddenFiles])) ?? []
        return items.filter {
            guard RecordingStore.isRecordingId($0.lastPathComponent),
                  let v = try? $0.resourceValues(forKeys: Set(keys)) else { return false }
            return v.isDirectory == true && v.isSymbolicLink != true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func run(from: URL, to: URL, exclude: Set<String>, queue: QueuePort,
                    move: (URL, URL) throws -> Void = moveDirectory) -> Report {
        var report = Report()
        let fm = FileManager.default
        for dir in candidates(in: from) {
            let id = dir.lastPathComponent
            if exclude.contains(id) { report.active.append(id); continue }
            let target = to.appendingPathComponent(id, isDirectory: true)
            if fm.fileExists(atPath: target.path) { report.conflicts.append(id); continue }
            guard queue.hold(recordingId: id) else { report.busy.append(id); continue }
            do {
                let processing = try RecordingProcessingLock(directory: dir)
                defer { withExtendedLifetime(processing) {} }
                try move(dir, target)
                queue.relocate(recordingId: id, to: target)
                report.moved.append(id)
            } catch RecordingProcessingLock.Failure.busy {
                queue.release(recordingId: id)
                report.busy.append(id)
            } catch {
                queue.release(recordingId: id)
                report.failed.append(id)
                log.error("migration failed id=\(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        log.notice("migration moved=\(report.moved.count, privacy: .public) left=\(report.left, privacy: .public)")
        return report
    }

    /// Тот же том — атомарный rename. Другой том — копия во временный каталог рядом с целью, rename,
    /// и только потом удаление исходного: при сбое копирования исходный каталог цел, временный удаляется.
    static func moveDirectory(_ src: URL, _ dst: URL) throws {
        if rename(src.path, dst.path) == 0 { return }
        let code = errno
        guard code == EXDEV else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        let fm = FileManager.default
        let tmp = dst.deletingLastPathComponent().appendingPathComponent(".\(dst.lastPathComponent).moving-\(getpid())")
        try? fm.removeItem(at: tmp)
        do {
            try fm.copyItem(at: src, to: tmp)
            try fm.moveItem(at: tmp, to: dst)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        do { try fm.removeItem(at: src) }
        catch { log.error("migration: copied, old directory left: \(error.localizedDescription, privacy: .public)") }
    }
}
