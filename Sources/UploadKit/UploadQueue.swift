import Foundation
import Network
import os
import ProcessingLock

/// Очередь загрузок на диск: одна загрузка за раз, mic → system → meta.json последним.
/// Переживает перезапуск процесса, повторяет с backoff 2^n (до 10 мин), при появлении сети — сразу.
/// В простое воркер спит до ближайшего повтора/события — холостых пробуждений нет.
public final class UploadQueue: @unchecked Sendable {
    public static let partSize: Int64 = 8 * 1024 * 1024
    static let fileOrder = ["mic.m4a", "system.m4a", "speakers.json", "meta.json"]

    private static func order(_ progress: RecordingProgress) -> [String] {
        fileOrder.filter { $0 != "speakers.json" || progress.files[$0] != nil }
    }
    static let maxBackoff: TimeInterval = 600

    private let root: URL
    private let configProvider: @Sendable () -> (S3Config, S3Credentials)?
    private let transport: S3Transport
    private let now: @Sendable () -> Date

    private let lock = NSLock()
    private var entries: [QueueEntry] = []
    private var progress: [String: RecordingProgress] = [:]
    // Только история для UI, не очередь на диске; не растёт со временем.
    private var recentCompleted: [UploadItemStatus] = []
    private var running = false
    private var worker: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var lastPathSatisfied: Bool?
    private var onChangeHandler: (@Sendable ([UploadItemStatus]) -> Void)?
    private var pendingNotify = false
    // Сон воркера: continuation + поколение для защиты от потерянных/двойных пробуждений.
    private var wakeGeneration: UInt64 = 0
    private var wakeCont: CheckedContinuation<Void, Never>?
    private var wakeTimeoutItem: DispatchWorkItem?
    private var decideCalls = 0
    // Записи, которые сейчас переносятся в другую папку: воркер их не берёт, prune не удаляет.
    private var held = Set<String>()
    private let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "UploadKit")

    public var onChange: (@Sendable ([UploadItemStatus]) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return onChangeHandler }
        set { lock.lock(); onChangeHandler = newValue; lock.unlock() }
    }

    public convenience init(root: URL, config: @escaping @Sendable () -> (S3Config, S3Credentials)?) {
        self.init(root: root, config: config, transport: URLSessionS3Client(), now: { Date() })
    }

    /// Внутренний init для тестов: подмена транспорта и часов.
    init(root: URL, config: @escaping @Sendable () -> (S3Config, S3Credentials)?,
         transport: S3Transport, now: @escaping @Sendable () -> Date) {
        self.root = root
        self.configProvider = config
        self.transport = transport
        self.now = now
        // Очередь с диска читается сразу: enqueue до start() не затирает прежние записи.
        // Только чтение — второй процесс (testConnection из окна настроек) не пишет на диск.
        if let disk = AtomicJSON.read(QueueFile.self, from: root.appendingPathComponent("upload-queue.json")) {
            entries = disk.items
            for entry in entries {
                progress[entry.recordingId] = loadOrCreateProgress(entry)
            }
        }
    }

    deinit {
        monitor?.cancel()
        worker?.cancel()
        wakeTimeoutItem?.cancel()
    }

    // MARK: - Публичное API

    public func enqueue(recordingDirectory: URL, recordingId: String) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        lock.lock()
        let pruned = pruneEntriesLocked()
        if entries.contains(where: { $0.recordingId == recordingId }) {
            if pruned { wakeLocked() }
            lock.unlock()
            if pruned { notify() }
            return
        }
        let entry = QueueEntry(recordingId: recordingId, directory: recordingDirectory.path, enqueuedAt: now())
        entries.append(entry)
        if progress[recordingId] == nil {
            progress[recordingId] = loadOrCreateProgress(entry)
        }
        pruneEntriesLocked()
        persistQueueLocked()
        wakeLocked()
        lock.unlock()
        notify()
    }

    public func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        if let disk = AtomicJSON.read(QueueFile.self, from: queueURL) {
            var merged = disk.items
            for e in entries where !merged.contains(where: { $0.recordingId == e.recordingId }) {
                merged.append(e)
            }
            entries = merged
        }
        for entry in entries where progress[entry.recordingId] == nil {
            progress[entry.recordingId] = loadOrCreateProgress(entry)
        }
        pruneEntriesLocked()
        running = true
        startMonitorLocked()
        if worker == nil {
            worker = Task { [weak self] in
                await self?.workerLoop()
            }
        }
        wakeLocked()
        lock.unlock()
        notify()
    }

    /// Останавливает воркер и дожидается его выхода (добавлено к контракту для управляемого завершения).
    public func stop() async {
        let task: Task<Void, Never>? = withLock {
            running = false
            let t = worker
            worker = nil
            monitor?.cancel()
            monitor = nil
            lastPathSatisfied = nil
            wakeLocked()
            return t
        }
        task?.cancel()
        await task?.value
    }

    public func retryNow() {
        lock.lock()
        pruneEntriesLocked()
        for (id, var p) in progress where p.state == .waitingRetry || p.state == .failed {
            p.state = .pending
            p.nextRetryAt = nil
            p.attempts = 0
            progress[id] = p
            persistProgressLocked(id)
        }
        wakeLocked()
        lock.unlock()
        notify()
    }

    /// Приложение вызывает после сохранения настроек/кредов: будит воркер и
    /// сбрасывает failed (авторизация/конфиг) в pending; убирает устаревшие элементы очереди.
    public func configChanged() {
        withLock {
            pruneEntriesLocked()
            for (id, var p) in progress where p.state == .failed {
                p.state = .pending
                p.nextRetryAt = nil
                p.attempts = 0
                progress[id] = p
                persistProgressLocked(id)
            }
            wakeLocked()
        }
        notify()
    }

    /// Проверка конфига (по контракту — на UploadQueue); реализация в S3Config.validate.
    public static func validate(_ config: S3Config) -> String? {
        S3Config.validate(config)
    }

    public func statuses() -> [UploadItemStatus] {
        lock.lock()
        defer { lock.unlock() }
        return statusesLocked()
    }

    public func cleanup(retentionDays: Int) {
        cleanup(retentionDays: retentionDays, recordings: root.appendingPathComponent("recordings"))
    }

    /// Чистка в заданной папке записей (папку выбирает пользователь).
    public func cleanup(retentionDays: Int, recordings recordingsRoot: URL) {
        let cutoff = now().addingTimeInterval(-TimeInterval(retentionDays) * 86400)
        let dirs = (try? FileManager.default.contentsOfDirectory(at: recordingsRoot,
                                                                 includingPropertiesForKeys: nil)) ?? []
        var removed: [String] = []
        for dir in dirs {
            // Удаляем только каталоги с подтверждённой загрузкой старше N дней.
            guard let values = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let p = AtomicJSON.read(RecordingProgress.self,
                                          from: dir.appendingPathComponent("upload.json")),
                  let uploadedAt = p.uploadedAt, uploadedAt < cutoff else { continue }
            do {
                let processing = try RecordingProcessingLock(directory: dir)
                defer { withExtendedLifetime(processing) {} }
                guard let current = AtomicJSON.read(RecordingProgress.self, from: dir.appendingPathComponent("upload.json")),
                      current.recordingId == p.recordingId, current.uploadedAt == uploadedAt else { continue }
                try FileManager.default.removeItem(at: dir)
                removed.append(p.recordingId)
            } catch RecordingProcessingLock.Failure.busy {
                continue
            } catch {
                log.error("cleanup: не удалось удалить \(dir.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        guard !removed.isEmpty else { return }
        lock.lock()
        entries.removeAll { removed.contains($0.recordingId) }
        recentCompleted.removeAll { removed.contains($0.recordingId) }
        for id in removed { progress.removeValue(forKey: id) }
        persistQueueLocked()
        lock.unlock()
        notify()
    }

    // MARK: - Перенос папки записей и выключение выгрузки

    /// Не брать запись в работу, пока каталог переносится. false — её файл выгружается прямо сейчас.
    public func hold(recordingId id: String) -> Bool {
        withLock {
            if progress[id]?.state == .uploading { return false }
            held.insert(id)
            return true
        }
    }

    /// Каталог записи перенесён: новый путь в очереди и upload.json там же; удержание снимается.
    public func relocate(recordingId id: String, to directory: URL) {
        withLock {
            held.remove(id)
            if let i = entries.firstIndex(where: { $0.recordingId == id }) {
                entries[i].directory = directory.path
                persistQueueLocked()
                persistProgressLocked(id)
            }
            wakeLocked()
        }
    }

    /// Перенос не удался: запись остаётся на старом месте.
    public func release(recordingId id: String) {
        withLock { held.remove(id); wakeLocked() }
    }

    /// Убрать записи из очереди (пользователь отказался выгружать прошлые). upload.json не трогается.
    public func discard(recordingIds ids: [String]) {
        guard !ids.isEmpty else { return }
        withLock {
            for id in ids where entries.contains(where: { $0.recordingId == id }) {
                if progress[id]?.state == .uploading { continue }
                removeEntryLocked(id, reason: "discarded")
            }
            persistQueueLocked()
        }
        notify()
    }

    /// Выгрузка выключена: воркер и монитор сети останавливаются, очередь на диске остаётся.
    /// start() после suspend() запускает новый воркер сразу, не дожидаясь выхода старого.
    public func suspend() {
        let task: Task<Void, Never>? = withLock {
            running = false
            let t = worker
            worker = nil
            monitor?.cancel()
            monitor = nil
            lastPathSatisfied = nil
            wakeLocked()
            return t
        }
        task?.cancel()
        Task { [weak self] in
            await task?.value
            // Прерванная выгрузка не должна выглядеть идущей (hold отказал бы в переносе).
            guard let self else { return }
            self.withLock {
                guard !self.running else { return }
                for (id, var p) in self.progress where p.state == .uploading {
                    p.state = .pending
                    self.progress[id] = p
                }
            }
        }
    }

    public func testConnection() async throws {
        guard let (cfg, creds) = configProvider() else { throw UploadLocalError.notConfigured }
        if let msg = S3Config.validate(cfg) { throw UploadLocalError.invalidConfig(msg) }
        let prefix = cfg.prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = "\(prefix)/_healthcheck/\(ProcessInfo.processInfo.hostName).txt"
        let body = Data("ok \(ISO8601DateFormatter().string(from: now()))\n".utf8)
        _ = try await transport.putObject(key: key, body: body, contentType: "text/plain",
                                          config: cfg, credentials: creds)
    }

    // MARK: - Воркер

    private enum WorkAction {
        case exit
        case wait(TimeInterval?)   // nil = спать до события (очередь пуста/нет конфига)
        case upload(recordingId: String, fileName: String, config: S3Config, credentials: S3Credentials)
    }

    private func workerLoop() async {
        while true {
            if Task.isCancelled { return }
            let (action, gen) = decide()
            if takePendingNotify() { notify() }
            switch action {
            case .exit:
                return
            case .wait(let seconds):
                await park(timeout: seconds, sinceGeneration: gen)
            case .upload(let id, let fileName, let cfg, let creds):
                await performUpload(recordingId: id, fileName: fileName, config: cfg, credentials: creds)
            }
        }
    }

    private func decide() -> (WorkAction, UInt64) {
        struct Item {
            let entry: QueueEntry
            let state: UploadState
            let nextRetryAt: Date?
        }
        let snap = withLock { () -> (Bool, [Item], UInt64) in
            decideCalls += 1
            if running { pruneEntriesLocked() }
            let items = entries.map { e in
                let p = progress[e.recordingId]
                return Item(entry: e, state: p?.state ?? .pending, nextRetryAt: p?.nextRetryAt)
            }
            return (running, items, wakeGeneration)
        }
        guard snap.0 else { return (.exit, snap.2) }
        // configProvider вне замка: провайдер может ходить в Keychain/UserDefaults,
        // UI (statuses/enqueue) не должен висеть.
        guard let (cfg, creds) = configProvider() else { return (.wait(nil), snap.2) }
        var nearestRetry = TimeInterval.infinity
        for item in snap.1 {
            if item.state == .done || item.state == .failed { continue }
            if item.state == .waitingRetry, let t = item.nextRetryAt {
                let dt = t.timeIntervalSince(now())
                if dt > 0 {
                    nearestRetry = min(nearestRetry, dt)
                    continue
                }
            }
            let picked = withLock { () -> String? in
                guard !held.contains(item.entry.recordingId),
                      var p = progress[item.entry.recordingId],
                      p.state != .done, p.state != .failed else { return nil }
                if p.state == .waitingRetry, let t = p.nextRetryAt, t.timeIntervalSince(now()) > 0 { return nil }
                // назначение фиксируется при начале загрузки; сменилось до uploaded_at —
                // сбрасываем прогресс и выгружаем весь комплект в новое назначение.
                if p.uploadedAt == nil {
                    let dest = UploadDestination(config: cfg)
                    if let saved = p.destination {
                        if saved != dest {
                            for name in p.files.keys {
                                p.files[name]?.state = .pending
                                p.files[name]?.etag = nil
                                p.files[name]?.uploadId = nil
                                p.files[name]?.parts = []
                                p.files[name]?.bytesSent = 0
                            }
                            p.destination = dest
                            p.attempts = 0
                            p.lastError = nil
                            p.nextRetryAt = nil
                            p.state = .pending
                            persistProgressLocked(item.entry.recordingId)
                            pendingNotify = true
                        }
                    } else {
                        p.destination = dest
                        persistProgressLocked(item.entry.recordingId)
                    }
                }
                guard let fileName = Self.order(p).first(where: { p.files[$0]?.state != .done }) else {
                    finalizeIfCompleteLocked(&p, id: item.entry.recordingId)
                    return nil
                }
                p.state = .uploading
                p.files[fileName, default: FileProgress()].state = .uploading
                progress[item.entry.recordingId] = p
                persistProgressLocked(item.entry.recordingId)
                pendingNotify = true
                return fileName
            }
            if let fileName = picked {
                return (.upload(recordingId: item.entry.recordingId, fileName: fileName,
                                config: cfg, credentials: creds), snap.2)
            }
        }
        if nearestRetry < .infinity { return (.wait(nearestRetry), snap.2) }
        return (.wait(nil), snap.2)
    }

    /// Сон до timeout (nil = бессрочно) или до wakeLocked. Поколение защищает от
    /// потерянного пробуждения: если сигнал пришёл после снимка decide — не засыпаем.
    private func park(timeout: TimeInterval?, sinceGeneration gen: UInt64) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let parked = withLock { () -> Bool in
                guard running, wakeGeneration == gen else { return false }
                wakeCont = cont
                wakeTimeoutItem?.cancel()
                wakeTimeoutItem = nil
                if let timeout {
                    let myGen = wakeGeneration
                    let item = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.withLock {
                            if self.wakeGeneration == myGen, let c = self.wakeCont {
                                self.wakeCont = nil
                                self.wakeGeneration &+= 1
                                c.resume()
                            }
                        }
                    }
                    wakeTimeoutItem = item
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: item)
                }
                return true
            }
            if !parked { cont.resume() }
        }
    }

    /// Разбудить воркер (вызывать под замком).
    private func wakeLocked() {
        wakeGeneration &+= 1
        wakeTimeoutItem?.cancel()
        wakeTimeoutItem = nil
        if let c = wakeCont {
            wakeCont = nil
            c.resume()
        }
    }

    /// Тестовый хук: пнуть воркер после сдвига тестовых часов.
    func wakeWorker() {
        withLock { wakeLocked() }
    }

    /// Сколько раз воркер просыпался и принимал решение (для проверки отсутствия холостого цикла).
    func decideCallCount() -> Int {
        withLock { decideCalls }
    }

    private func performUpload(recordingId: String, fileName: String,
                               config: S3Config, credentials: S3Credentials) async {
        let entry = withLock { entries.first { $0.recordingId == recordingId } }
        guard let entry else { return }
        let dirURL = URL(fileURLWithPath: entry.directory)
        let fileURL = dirURL.appendingPathComponent(fileName)

        do {
            // Ошибка конфигурации — failed с понятным текстом, без падения процесса.
            if let msg = S3Config.validate(config) { throw UploadLocalError.invalidConfig(msg) }
            let key = objectKey(recordingId: recordingId, fileName: fileName, config: config, entry: entry)
            guard let size = fileSize(fileURL) else { throw UploadLocalError.fileMissing(fileName) }
            var fp = withLock { () -> FileProgress in
                var fp = progress[recordingId]?.files[fileName] ?? FileProgress()
                if fp.bytesTotal != size {
                    // Файл изменился с прошлой попытки — начинаем его заново.
                    fp = FileProgress()
                    fp.bytesTotal = size
                }
                fp.state = .uploading
                progress[recordingId]?.files[fileName] = fp
                return fp
            }

            if size <= Self.partSize {
                let data = try Data(contentsOf: fileURL)
                let etag = try await transport.putObject(key: key, body: data,
                                                         contentType: contentType(fileName),
                                                         config: config, credentials: credentials)
                if Task.isCancelled { return }
                withLock {
                    fp.state = .done
                    fp.etag = etag
                    fp.bytesSent = size
                    progress[recordingId]?.files[fileName] = fp
                    fileDoneLocked(recordingId)
                    persistProgressLocked(recordingId)
                }
                notify()
            } else {
                var uploadId = fp.uploadId
                if uploadId == nil {
                    let newId = try await transport.createMultipartUpload(key: key,
                                                                          contentType: contentType(fileName),
                                                                          config: config, credentials: credentials)
                    if Task.isCancelled { return }
                    uploadId = newId
                    withLock {
                        fp.uploadId = newId
                        progress[recordingId]?.files[fileName] = fp
                        persistProgressLocked(recordingId)
                    }
                    notify()
                }
                let handle = try FileHandle(forReadingFrom: fileURL)
                defer { try? handle.close() }
                let totalParts = Int((size + Self.partSize - 1) / Self.partSize)
                for n in 1...totalParts {
                    if Task.isCancelled { return }
                    let already = withLock {
                        progress[recordingId]?.files[fileName]?.parts.contains { $0.number == n } ?? false
                    }
                    if already { continue }
                    try handle.seek(toOffset: UInt64(n - 1) * UInt64(Self.partSize))
                    let chunk = try handle.read(upToCount: Int(Self.partSize)) ?? Data()
                    let etag = try await transport.uploadPart(key: key, uploadId: uploadId!, partNumber: n,
                                                              body: chunk, config: config, credentials: credentials)
                    if Task.isCancelled { return }
                    withLock {
                        fp = progress[recordingId]?.files[fileName] ?? fp
                        fp.parts.append(UploadedPart(number: n, etag: etag))
                        fp.bytesSent = min(Int64(n) * Self.partSize, size)
                        fp.uploadId = uploadId
                        progress[recordingId]?.files[fileName] = fp
                        // Состояние на диск после каждой части — докачка после падения.
                        persistProgressLocked(recordingId)
                    }
                    notify()
                }
                let parts = withLock { progress[recordingId]?.files[fileName]?.parts ?? [] }
                let etag = try await transport.completeMultipartUpload(key: key, uploadId: uploadId!,
                                                                       parts: parts, config: config,
                                                                       credentials: credentials)
                if Task.isCancelled { return }
                withLock {
                    fp.state = .done
                    fp.etag = etag
                    fp.bytesSent = size
                    fp.uploadId = nil
                    progress[recordingId]?.files[fileName] = fp
                    fileDoneLocked(recordingId)
                    persistProgressLocked(recordingId)
                }
                notify()
            }
        } catch {
            if Task.isCancelled { return }
            handleUploadError(error, recordingId: recordingId, fileName: fileName)
        }
    }

    private func handleUploadError(_ error: Error, recordingId: String, fileName: String) {
        lock.lock()
        pruneEntriesLocked()
        guard var p = progress[recordingId] else { lock.unlock(); notify(); return }
        if let s3 = error as? S3Error {
            if s3.isNoSuchUpload {
                // Сервер забыл uploadId — начинаем multipart заново.
                p.files[fileName]?.uploadId = nil
                p.files[fileName]?.parts = []
                p.files[fileName]?.bytesSent = 0
                p.files[fileName]?.state = .pending
                p.attempts += 1
                p.lastError = s3.userMessage
                if p.attempts <= 3 {
                    p.state = .pending
                    p.nextRetryAt = nil
                } else {
                    p.state = .waitingRetry
                    p.nextRetryAt = now().addingTimeInterval(backoff(p.attempts))
                }
                progress[recordingId] = p
                persistProgressLocked(recordingId)
                lock.unlock()
                notify()
                return
            }
            if !s3.isRetryable {
                // 4xx (в т.ч. авторизация): состояние failed, без автоматических повторов.
                p.state = .failed
                p.lastError = s3.userMessage
                p.nextRetryAt = nil
                progress[recordingId] = p
                persistProgressLocked(recordingId)
                lock.unlock()
                notify()
                return
            }
        }
        if let local = error as? UploadLocalError, case .invalidConfig = local {
            // Ошибка конфигурации: failed, повтор только после configChanged/retryNow.
            p.state = .failed
            p.lastError = local.userMessage
            p.nextRetryAt = nil
            progress[recordingId] = p
            persistProgressLocked(recordingId)
            lock.unlock()
            notify()
            return
        }
        p.attempts += 1
        let delay = backoff(p.attempts)
        p.state = .waitingRetry
        p.nextRetryAt = now().addingTimeInterval(delay)
        if let s3 = error as? S3Error {
            p.lastError = s3.userMessage
        } else if let local = error as? UploadLocalError {
            p.lastError = local.userMessage
        } else {
            p.lastError = error.localizedDescription
        }
        progress[recordingId] = p
        persistProgressLocked(recordingId)
        lock.unlock()
        notify()
    }

    // MARK: - Состояние под замком

    private func fileDoneLocked(_ id: String) {
        pruneEntriesLocked()
        guard var p = progress[id] else { return }
        p.attempts = 0
        p.lastError = nil
        p.nextRetryAt = nil
        finalizeIfCompleteLocked(&p, id: id)
        if p.state != .done { p.state = .pending; progress[id] = p }
    }

    private func finalizeIfCompleteLocked(_ p: inout RecordingProgress, id: String) {
        let allDone = Self.order(p).allSatisfy { p.files[$0]?.state == .done }
        if allDone {
            p.state = .done
            p.uploadedAt = now()
            p.nextRetryAt = nil
            progress[id] = p
            persistProgressLocked(id)
            recentCompleted.removeAll { $0.recordingId == id }
            recentCompleted.append(status(id: id, progress: p))
            if recentCompleted.count > 3 { recentCompleted.removeFirst(recentCompleted.count - 3) }
            removeEntryLocked(id, reason: "uploaded")
            persistQueueLocked()
            pendingNotify = true
        }
    }

    private func statusesLocked() -> [UploadItemStatus] {
        recentCompleted + entries.map { e in
            let p = progress[e.recordingId] ?? RecordingProgress(recordingId: e.recordingId)
            return status(id: e.recordingId, progress: p)
        }
    }

    private func status(id: String, progress p: RecordingProgress) -> UploadItemStatus {
        UploadItemStatus(recordingId: id, state: p.state,
                         bytesSent: p.files.values.reduce(0) { $0 + $1.bytesSent },
                         bytesTotal: p.files.values.reduce(0) { $0 + $1.bytesTotal },
                         attempts: p.attempts, lastError: p.lastError, nextRetryAt: p.nextRetryAt)
    }

    // ENOENT отличаем от отказа доступа; отсутствие отдельной дорожки не удаляет запись из очереди.
    private func directoryMissing(_ path: String) -> Bool {
        do { _ = try FileManager.default.attributesOfItem(atPath: path); return false }
        catch let error as CocoaError { return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile }
        catch { return false }
    }

    private func removeEntryLocked(_ id: String, reason: String) {
        entries.removeAll { $0.recordingId == id }
        progress.removeValue(forKey: id)
        pendingNotify = true
        log.notice("queue removed id=\(id, privacy: .public) reason=\(reason, privacy: .public)")
    }

    @discardableResult
    private func pruneEntriesLocked() -> Bool {
        var removals: [(String, String)] = []
        for entry in entries where !held.contains(entry.recordingId) {
            if directoryMissing(entry.directory) { removals.append((entry.recordingId, "directory-missing")) }
            else if progress[entry.recordingId]?.uploadedAt != nil || AtomicJSON.read(RecordingProgress.self,
                from: URL(fileURLWithPath: entry.directory).appendingPathComponent("upload.json"))?.uploadedAt != nil {
                removals.append((entry.recordingId, "uploaded"))
            }
        }
        guard !removals.isEmpty else { return false }
        for (id, reason) in removals { removeEntryLocked(id, reason: reason) }
        persistQueueLocked()
        return true
    }

    private func loadOrCreateProgress(_ entry: QueueEntry) -> RecordingProgress {
        let dir = URL(fileURLWithPath: entry.directory)
        var p = AtomicJSON.read(RecordingProgress.self,
                                from: dir.appendingPathComponent("upload.json"))
            ?? RecordingProgress(recordingId: entry.recordingId)
        if p.uploadedAt != nil {
            p.state = .done
        } else if p.state == .uploading {
            p.state = .pending
        }
        for name in Self.fileOrder {
            if name == "speakers.json", !FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), p.files[name] == nil { continue }
            let size = fileSize(dir.appendingPathComponent(name)) ?? 0
            if var fp = p.files[name] {
                if fp.state != .done && fp.bytesTotal != size {
                    fp = FileProgress()
                    fp.bytesTotal = size
                    p.files[name] = fp
                }
            } else {
                p.files[name] = FileProgress(bytesTotal: size)
                if name == "speakers.json", p.uploadedAt == nil { p.files["meta.json"] = nil }
            }
        }
        return p
    }

    // MARK: - Персистентность

    private var queueURL: URL { root.appendingPathComponent("upload-queue.json") }

    private func persistQueueLocked() {
        do {
            try AtomicJSON.write(QueueFile(items: entries), to: queueURL)
        } catch {
            log.error("не удалось записать upload-queue.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func persistProgressLocked(_ id: String) {
        guard let p = progress[id],
              let entry = entries.first(where: { $0.recordingId == id }) else { return }
        let url = URL(fileURLWithPath: entry.directory).appendingPathComponent("upload.json")
        do {
            try AtomicJSON.write(p, to: url)
        } catch {
            log.error("не удалось записать upload.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Сеть

    private func startMonitorLocked() {
        let m = NWPathMonitor()
        monitor = m
        m.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = path.status == .satisfied
            self.lock.lock()
            let was = self.lastPathSatisfied
            self.lastPathSatisfied = satisfied
            var changed = false
            if satisfied && was == false {
                for (id, var p) in self.progress where p.state == .waitingRetry {
                    p.state = .pending
                    p.nextRetryAt = nil
                    self.progress[id] = p
                    self.persistProgressLocked(id)
                    changed = true
                }
            }
            if changed { self.wakeLocked() }
            self.lock.unlock()
            if changed { self.notify() }
        }
        m.start(queue: DispatchQueue(label: "uploadkit.pathmonitor"))
    }

    private func takePendingNotify() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let v = pendingNotify
        pendingNotify = false
        return v
    }

    private func notify() {
        lock.lock()
        let handler = onChangeHandler
        let snapshot = statusesLocked()
        lock.unlock()
        handler?(snapshot)
    }

    // MARK: - Утилиты

    private func backoff(_ attempts: Int) -> TimeInterval {
        min(pow(2.0, Double(attempts)), Self.maxBackoff)
    }

    private func fileSize(_ url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64 else { return nil }
        return size
    }

    private func contentType(_ fileName: String) -> String {
        if fileName.hasSuffix(".m4a") { return "audio/mp4" }
        if fileName.hasSuffix(".json") { return "application/json" }
        return "application/octet-stream"
    }

    private func objectKey(recordingId: String, fileName: String, config: S3Config, entry: QueueEntry) -> String {
        let prefix = config.prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let digits = String(recordingId.prefix(8))
        let datePath: String
        if digits.count == 8, digits.allSatisfy({ $0.isNumber }) {
            datePath = "\(digits.prefix(4))/\(digits.dropFirst(4).prefix(2))/\(digits.suffix(2))"
        } else {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy/MM/dd"
            datePath = f.string(from: entry.enqueuedAt)
        }
        return "\(prefix)/\(datePath)/\(recordingId)/\(fileName)"
    }

    /// Синхронная секция под замком (вызывается в т.ч. из async-контекста).
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
