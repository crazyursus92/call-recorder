import Foundation
import os
import CaptureKit
import SpeakerCore

/// Работа с каталогами записей: meta.json, поиск того, что нужно загрузить. Не зависит от main и UI.
enum RecordingStore {
    static let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "store")

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    }

    /// meta.json по схеме SPEC.md; session.json (если нет — «Неизвестно»).
    static func writeMeta(dir: URL, result: CaptureResult) throws {
        let session: SessionInfo
        if let data = try? Data(contentsOf: dir.appendingPathComponent("session.json")),
           let s = try? JSONDecoder().decode(SessionInfo.self, from: data) {
            session = s
        } else {
            session = SessionInfo(app: "unknown", appName: "Неизвестно", windowTitle: nil)
        }
        var meta = RecordingMeta(
            recordingId: dir.lastPathComponent, startedAt: Iso.string(result.startedAt),
            endedAt: Iso.string(result.endedAt), durationSec: Int(result.durationSec.rounded()),
            app: session.app, appName: session.appName, windowTitle: session.windowTitle,
            sampleRate: result.sampleRate, device: DeviceName.current, appVersion: appVersion)
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(SpeakerFiles.final).path) { meta.speakers = .init() }
        meta.split = session.split
        try JSONFile.write(meta, to: dir.appendingPathComponent("meta.json"))
    }

    /// Результат по capture.json финализированной записи (обе дорожки на месте), иначе nil.
    static func finalizedResult(dir: URL) -> CaptureResult? {
        let fm = FileManager.default
        let mic = dir.appendingPathComponent("mic.m4a"), sys = dir.appendingPathComponent("system.m4a")
        guard fm.fileExists(atPath: mic.path), fm.fileExists(atPath: sys.path),
              let data = try? Data(contentsOf: dir.appendingPathComponent("capture.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["status"] as? String == "finalized",
              let s = (obj["started_at"] as? String).flatMap(Iso.date),
              let e = (obj["ended_at"] as? String).flatMap(Iso.date) else { return nil }
        return CaptureResult(directory: dir, micURL: mic, systemURL: sys, startedAt: s, endedAt: e,
                             durationSec: e.timeIntervalSince(s), sampleRate: obj["sample_rate"] as? Int ?? 48_000)
    }

    /// Загрузка этой записи уже завершена (upload.json: uploaded_at).
    static func isUploaded(dir: URL) -> Bool {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("upload.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let v = obj["uploaded_at"], !(v is NSNull) else { return false }
        return true
    }

    /// каталоги — источник правды. Каждый finalized-каталог с обеими дорожками без uploaded_at
    /// достраивает meta.json (если нет) и ставится в очередь (enqueue идемпотентен).
    /// `since` — пользователь отказался выгружать записи, начатые раньше.
    @discardableResult
    static func enqueueAllPending(recordings: URL, queue: QueuePort, since: Date? = nil) -> [String] {
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: recordings, includingPropertiesForKeys: nil)) ?? []
        var ids: [String] = []
        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let result = finalizedResult(dir: dir), !isUploaded(dir: dir) else { continue }
            if let since, result.startedAt < since { continue }
            let hasSpeakerJournal = FileManager.default.fileExists(atPath: dir.appendingPathComponent(SpeakerFiles.journal).path)
            if hasSpeakerJournal {
                do { try SpeakerFiles.finalize(in: dir, duration: result.durationSec) }
                catch { log.error("speakers recovery failed: \(error.localizedDescription, privacy: .private)"); continue }
            }
            if hasSpeakerJournal || FileManager.default.fileExists(atPath: dir.appendingPathComponent(SpeakerFiles.final).path)
                || !FileManager.default.fileExists(atPath: dir.appendingPathComponent("meta.json").path) {
                do { try writeMeta(dir: dir, result: result) }
                catch { log.error("meta failed: \(error.localizedDescription, privacy: .public)"); continue }
            }
            queue.enqueue(recordingDirectory: dir, recordingId: dir.lastPathComponent)
            ids.append(dir.lastPathComponent)
        }
        return ids
    }

    /// Время начала по recording_id (yyyyMMdd-HHmmss-xxxx, местное время); nil — имя не похоже на запись.
    static func recordingDate(id: String) -> Date? {
        guard isRecordingId(id) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.date(from: String(id.prefix(15)))
    }

    /// Имя вида yyyyMMdd-HHmmss-xxxx (только форма, без разбора даты: время в переход на летнее время тоже годится).
    static func isRecordingId(_ id: String) -> Bool {
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0].count == 8 && parts[1].count == 6 && !parts[2].isEmpty
            && parts[0].allSatisfy { $0.isASCII && $0.isNumber } && parts[1].allSatisfy { $0.isASCII && $0.isNumber }
            && parts[2].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Сколько сохранённых записей ещё не выгружено (вопрос «выгрузить N прошлых записей?»). Только чтение.
    static func pendingUploadCount(recordings: URL) -> Int {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: recordings, includingPropertiesForKeys: nil)) ?? []
        return dirs.filter { finalizedResult(dir: $0) != nil && !isUploaded(dir: $0) }.count
    }

    /// восстанавливаем только заранее снятый список кандидатов, живые каталоги не трогаем.
    static func recover(candidates: [URL], recover: (URL) throws -> CaptureResult) {
        for dir in candidates {
            do { _ = try recover(dir) }
            catch { log.error("recover failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    // MARK: - Карантин

    /// Маркер CaptureKit: восстановление не удалось, каталог больше не пытаемся восстанавливать.
    static let quarantineMarker = ".recovery-failed.json"

    enum QuarantineVerdict: Equatable { case notQuarantined, removeEmpty, removeExpired, keep }

    /// Есть ли в каталоге аудио: любой m4a или непустой aac.
    static func hasAudioData(dir: URL) -> Bool {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])) ?? []
        for f in files {
            let ext = f.pathExtension.lowercased()
            if ext == "m4a" { return true }
            if ext == "aac", let size = try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 { return true }
        }
        return false
    }

    /// Каталог в карантине без аудио удаляется сразу; с аудио — остаётся на ручной разбор,
    /// но не дольше retentionDays (если > 0), как и загруженные записи.
    static func quarantineVerdict(dir: URL, retentionDays: Int, now: Date) -> QuarantineVerdict {
        let fm = FileManager.default
        let marker = dir.appendingPathComponent(quarantineMarker)
        guard let attrs = try? fm.attributesOfItem(atPath: marker.path),
              attrs[.type] as? FileAttributeType == .typeRegular else { return .notQuarantined }
        if !hasAudioData(dir: dir) { return .removeEmpty }
        guard retentionDays > 0, let since = attrs[.modificationDate] as? Date else { return .keep }
        return now.timeIntervalSince(since) > TimeInterval(retentionDays) * 86_400 ? .removeExpired : .keep
    }

    /// Чистка карантина при старте (после recovery) и раз в сутки. Возвращает удалённые recording_id.
    @discardableResult
    static func cleanQuarantine(recordings: URL, retentionDays: Int, now: Date = Date()) -> [String] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: recordings, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        var removed: [String] = []
        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let v = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  v.isDirectory == true, v.isSymbolicLink != true else { continue }
            switch quarantineVerdict(dir: dir, retentionDays: retentionDays, now: now) {
            case .notQuarantined, .keep: continue
            case .removeEmpty, .removeExpired:
                do {
                    try fm.removeItem(at: dir)
                    removed.append(dir.lastPathComponent)
                } catch {
                    log.error("quarantine cleanup failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        if !removed.isEmpty { log.info("quarantine removed: \(removed.joined(separator: ","), privacy: .public)") }
        return removed
    }
}
