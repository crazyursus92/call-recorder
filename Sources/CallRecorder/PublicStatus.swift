import Foundation
import UploadKit

// Публичный статус для внешних виджетов (мод deskmods и т. п.): `<root>/public/status.json`,
// `<root>/public/events.jsonl` и distributed notification. Только несекретные поля: без ключей, путей к аудио
// и имён говорящих. Описание формата — docs/STATUS-API.md.

/// Что публикуем: срез состояния приложения без таймстемпов.
struct PublicInput: Equatable {
    struct Recording: Equatable {
        var id: String
        var startedAt: Date
        var manual: Bool
        var sourceApp: String?
        var sourceName: String
        var title: String?
        var speakerTracking: Bool
        var split: RecordingSplit? = nil
    }

    /// idle | recording | saving (error вычисляется из `error`).
    var phase: String
    var autoRecord: Bool
    var recording: Recording?
    var uploads: [UploadItemStatus]
    var error: String?
    var lastSaved: SavedRecording? = nil
    /// «Выгружать в S3» включено и настроено; иначе upload.enabled=false и ошибок выгрузки нет.
    var uploadEnabled: Bool = true

    static let idle = PublicInput(phase: "idle", autoRecord: false, recording: nil, uploads: [], error: nil)

    @MainActor
    static func from(_ c: RecorderController, autoRecord: Bool) -> PublicInput {
        let phase: String
        switch c.phase {
        case .recording: phase = "recording"
        case .saving: phase = "saving"
        case .idle, .recovering: phase = "idle"
        }
        let rec = c.session.map {
            Recording(id: $0.id, startedAt: $0.startedAt, manual: $0.manual, sourceApp: $0.appBundleID,
                      sourceName: $0.appName, title: $0.windowTitle, speakerTracking: c.isSpeakerTracking, split: $0.split)
        }
        return PublicInput(phase: phase, autoRecord: autoRecord, recording: rec, uploads: c.uploadSnapshot(),
                           error: c.displayError, lastSaved: c.lastSavedRecording, uploadEnabled: c.uploadsActive)
    }
}

enum PublicStatusFormat {
    static let schema = 1
    static let eventsLimit = 256 * 1024
    static let notificationName = "org.aozhiganov.callrecorder.public.status"
    /// Прежнее имя: на него уже могут быть подписаны виджеты.
    static let oldNotificationName = "dev.local.CallRecorder.public.status"

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    /// Убирает из текста ошибки пути (в том числе к аудио) и ограничивает длину.
    static func sanitize(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        let noPaths = s.replacingOccurrences(of: #"(~|/)[^\s"'«»,;:]*/[^\s"'«»,;:]*"#, with: "…", options: .regularExpression)
        return noPaths.count > 300 ? String(noPaths.prefix(299)) + "…" : noPaths
    }

    static func json(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }
}

/// Публикатор. Пишет status.json только при изменении состояния и раз в 30 с (heartbeat); в простое других таймеров нет.
@MainActor
final class PublicStatusPublisher {
    struct LastRecording: Equatable { var id: String; var endedAt: Date; var durationSec: Int }

    let directory: URL
    var statusURL: URL { directory.appendingPathComponent("status.json") }
    var eventsURL: URL { directory.appendingPathComponent("events.jsonl") }
    var rotatedEventsURL: URL { directory.appendingPathComponent("events.1.jsonl") }

    private let prefs: AppPreferences
    private let input: () -> PublicInput
    private let now: () -> Date
    private let pid: Int32
    private let version: String
    private let notify: ((String) -> Void)?
    private let heartbeatInterval: TimeInterval

    private(set) var active = false
    private var prev: PublicInput?
    private var lastCore: NSDictionary?
    private var updatedAt = Date()
    private(set) var lastRecording: LastRecording?
    private(set) var lastUploaded: (id: String, at: Date?)?
    private var timer: Timer?
    private var observer: NSObjectProtocol?

    init(root: URL, prefs: AppPreferences, input: @escaping () -> PublicInput, now: @escaping () -> Date = Date.init,
         pid: Int32 = ProcessInfo.processInfo.processIdentifier,
         version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0",
         heartbeatInterval: TimeInterval = 30, notify: ((String) -> Void)? = PublicStatusPublisher.postDistributed) {
        directory = root.appendingPathComponent("public", isDirectory: true)
        self.prefs = prefs
        self.input = input
        self.now = now
        self.pid = pid
        self.version = version
        self.heartbeatInterval = heartbeatInterval
        self.notify = notify
    }

    /// Для нативных подписчиков: тот же JSON строкой; без токена, только несекретные поля.
    nonisolated static func postDistributed(_ json: String) {
        for name in [PublicStatusFormat.notificationName, PublicStatusFormat.oldNotificationName] {
            DistributedNotificationCenter.default().postNotificationName(
                DiagnosticIsolation.notification(name), object: nil, userInfo: ["json": json], deliverImmediately: true)
        }
    }

    var enabled: Bool { prefs.object(forKey: Keys.publicStatus) as? Bool ?? true }

    /// Подписка на изменения состояния (в том числе смену настроек — контроллер постит то же уведомление).
    func observe() {
        observer = NotificationCenter.default.addObserver(forName: .recordingStateChanged, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.update() }
        }
    }

    func start() { update() }

    func update() {
        guard enabled else { deactivate(); return }
        if !active { activate(); return }
        let cur = input()
        derive(from: prev ?? cur, to: cur)
        prev = cur
        writeStatus(cur, forceNotify: false)
    }

    /// Штатный выход: событие app_stopped и state "stopped".
    func stop() {
        guard active else { return }
        timer?.invalidate(); timer = nil
        appendEvent(["type": "app_stopped"])
        writeStatus(prev ?? .idle, stateOverride: "stopped", forceNotify: true)
        active = false
    }

    // MARK: Жизненный цикл

    private func activate() {
        active = true
        loadPersisted()
        let cur = input()
        baselineUploads(cur.uploads)
        prev = cur
        lastCore = nil
        appendEvent(["type": "app_started"])
        if let r = cur.recording { appendEvent(["type": "recording_started", "id": r.id, "source_app": r.sourceApp ?? NSNull()]) }
        writeStatus(cur, forceNotify: true)
        let t = Timer(timeInterval: heartbeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heartbeat() }
        }
        t.tolerance = heartbeatInterval / 6
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Настройку выключили: убрать публичные файлы, чтобы виджет не показывал устаревшее.
    private func deactivate() {
        timer?.invalidate(); timer = nil
        guard active else { return }
        active = false
        prev = nil
        lastCore = nil
        for url in [statusURL, eventsURL, rotatedEventsURL] { try? FileManager.default.removeItem(at: url) }
        notify?(String(decoding: PublicStatusFormat.json(["schema": PublicStatusFormat.schema, "state": "disabled",
                                                          "pid": Int(pid)]), as: UTF8.self))
    }

    func heartbeat() {
        guard active else { return }
        writeStatus(prev ?? input(), forceNotify: false, heartbeatOnly: true)
    }

    /// last_recording и last_uploaded переживают перезапуск: берём их из прошлого status.json.
    private func loadPersisted() {
        guard let data = try? Data(contentsOf: statusURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let parse: (Any?) -> Date? = { ($0 as? String).flatMap { ISO8601DateFormatter().date(from: $0) } }
        if let lr = obj["last_recording"] as? [String: Any], let id = lr["id"] as? String, let ended = parse(lr["ended_at"]) {
            lastRecording = LastRecording(id: id, endedAt: ended, durationSec: lr["duration_sec"] as? Int ?? 0)
        }
        if let up = obj["upload"] as? [String: Any], let id = up["last_uploaded"] as? String {
            lastUploaded = (id, parse(up["last_uploaded_at"]))
        }
    }

    private func baselineUploads(_ items: [UploadItemStatus]) {
        // Без событий: это то, что уже было до запуска. Последняя выгруженная — самая поздняя по id (id начинается с даты).
        if lastUploaded == nil, let id = items.filter({ $0.state == .done }).map(\.recordingId).max() {
            lastUploaded = (id, nil)
        }
    }

    // MARK: Переходы → события

    private func derive(from p: PublicInput, to c: PublicInput) {
        let t = now()
        if p.recording?.id != c.recording?.id {
            if let from = p.recording, let to = c.recording, let split = to.split, split.previousID == from.id {
                appendEvent(["type": "recording_split", "reason": split.reason.rawValue, "from_id": from.id, "to_id": to.id])
            }
            if let r = p.recording {
                let d = max(0, Int(t.timeIntervalSince(r.startedAt).rounded()))
                lastRecording = LastRecording(id: r.id, endedAt: t, durationSec: d)
                appendEvent(["type": "recording_stopped", "id": r.id, "source_app": r.sourceApp ?? NSNull(), "duration_sec": d])
            }
            if let r = c.recording {
                appendEvent(["type": "recording_started", "id": r.id, "source_app": r.sourceApp ?? NSNull()])
            }
        }
        let newError = c.error != nil && c.error != p.error
        if let saved = c.lastSaved, saved != p.lastSaved {
            appendEvent(["type": "saved", "id": saved.id, "duration_sec": saved.durationSec])
        } else if c.lastSaved == nil, p.phase == "saving", c.phase != "saving", !newError, let last = lastRecording {
            appendEvent(["type": "saved", "id": last.id, "duration_sec": last.durationSec])
        }
        if newError { appendEvent(["type": "error", "message": PublicStatusFormat.sanitize(c.error) ?? NSNull()]) }

        let before = Dictionary(p.uploads.map { ($0.recordingId, $0) }, uniquingKeysWith: { a, _ in a })
        for item in c.uploads {
            let old = before[item.recordingId]?.state
            guard old != item.state else { continue }
            switch item.state {
            case .uploading:
                appendEvent(["type": "upload_started", "id": item.recordingId])
            case .done where old != nil:
                lastUploaded = (item.recordingId, t)
                appendEvent(["type": "upload_done", "id": item.recordingId])
            case .failed, .waitingRetry:
                guard old != nil else { continue }
                appendEvent(["type": "upload_failed", "id": item.recordingId,
                             "message": PublicStatusFormat.sanitize(item.lastError) ?? NSNull()])
            default: break
            }
        }
    }

    // MARK: status.json

    func core(_ c: PublicInput, stateOverride: String? = nil) -> [String: Any] {
        let state = stateOverride ?? (c.phase == "idle" && c.error != nil ? "error" : c.phase)
        let rec: Any = c.recording.map { r -> [String: Any] in
            ["id": r.id, "started_at": PublicStatusFormat.iso(r.startedAt), "manual": r.manual,
             "source_app": r.sourceApp ?? NSNull(), "source_name": r.sourceName, "title": r.title ?? NSNull(),
             "speaker_tracking": r.speakerTracking]
        } ?? NSNull()
        let last: Any = lastRecording.map {
            ["id": $0.id, "ended_at": PublicStatusFormat.iso($0.endedAt), "duration_sec": $0.durationSec] as [String: Any]
        } ?? NSNull()
        let open = c.uploads.filter { $0.state != .done }
        let upload: [String: Any] = [
            "enabled": c.uploadEnabled,
            "pending": open.count,
            "uploading": c.uploads.first(where: { $0.state == .uploading })?.recordingId ?? NSNull(),
            "last_error": PublicStatusFormat.sanitize(open.compactMap(\.lastError).first) ?? NSNull(),
            "last_uploaded": lastUploaded?.id ?? NSNull(),
            "last_uploaded_at": lastUploaded?.at.map(PublicStatusFormat.iso) ?? NSNull(),
        ]
        return ["schema": PublicStatusFormat.schema, "pid": Int(pid), "app_version": version, "state": state,
                "auto_record": c.autoRecord, "recording": rec, "last_recording": last, "upload": upload,
                "error": PublicStatusFormat.sanitize(c.error) ?? NSNull()]
    }

    private func writeStatus(_ c: PublicInput, stateOverride: String? = nil, forceNotify: Bool, heartbeatOnly: Bool = false) {
        let coreDict = core(c, stateOverride: stateOverride)
        let changed = !(lastCore?.isEqual(to: coreDict) ?? false)
        if !changed && !heartbeatOnly && !forceNotify { return }   // ничего не изменилось — не трогаем диск
        let t = now()
        if changed { updatedAt = t; lastCore = coreDict as NSDictionary }
        var full = coreDict
        full["updated_at"] = PublicStatusFormat.iso(updatedAt)
        full["heartbeat_at"] = PublicStatusFormat.iso(t)
        let data = PublicStatusFormat.json(full)
        guard ensureDirectory(), Self.atomicWrite(data, to: statusURL) else { return }
        if changed || forceNotify { notify?(String(decoding: data, as: UTF8.self)) }
    }

    private func ensureDirectory() -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: directory.path, isDirectory: &isDir) { return isDir.boolValue }
        return (try? fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o755])) != nil
    }

    /// tmp + rename в том же каталоге: читатель видит либо старый, либо новый файл целиком.
    static func atomicWrite(_ data: Data, to url: URL) -> Bool {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o644])
        else { return false }
        chmod(tmp.path, 0o644)   // umask не должен урезать права
        if rename(tmp.path, url.path) != 0 { unlink(tmp.path); return false }
        return true
    }

    // MARK: events.jsonl

    private func appendEvent(_ fields: [String: Any]) {
        guard ensureDirectory() else { return }
        var e = fields
        e["ts"] = PublicStatusFormat.iso(now())
        var line = PublicStatusFormat.json(e)
        line.append(0x0A)
        let fm = FileManager.default
        // Ротация: одна копия events.1.jsonl.
        if let size = (try? fm.attributesOfItem(atPath: eventsURL.path))?[.size] as? Int,
           size + line.count > PublicStatusFormat.eventsLimit {
            try? fm.removeItem(at: rotatedEventsURL)
            try? fm.moveItem(at: eventsURL, to: rotatedEventsURL)
        }
        if !fm.fileExists(atPath: eventsURL.path) {
            fm.createFile(atPath: eventsURL.path, contents: nil, attributes: [.posixPermissions: 0o644])
            chmod(eventsURL.path, 0o644)
        }
        guard let h = try? FileHandle(forWritingTo: eventsURL) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: line)
    }
}
