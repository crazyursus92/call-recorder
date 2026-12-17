import Foundation

public final class CallCapture {
    private let directory: URL
    private let config: CaptureConfig
    private let queue = DispatchQueue(label: "CallRecorder.capture-control", autoreleaseFrequency: .workItem)
    private var graphStorage: AnyObject?
    private var writer: PairedAudioWriter?
    private var ring: AudioRing?
    private var manifest: CaptureManifest?
    private var timer: DispatchSourceTimer?
    private var rebuild: DispatchWorkItem?
    private var retrySchedule = GraphRetrySchedule()
    private var generation: UInt64 = 0
    private var running = false
    private var completed: CaptureResult?
    private var errorHandler: ((Error) -> Void)?
    private var lastCheckpoint: TimeInterval = 0
    private let trace = CaptureTrace()
    private var watchdog = CaptureWatchdog()
    private var failureReason: String?
    private var finalCounters: (callbacks: Int64, frames: Int64) = (0, 0)
    private var clockMismatchCount = 0

    var diagnosticMessages: [String] { queue.sync { trace.messages } }
    var diagnosticFailure: String? { queue.sync { failureReason } }
    public var diagnosticCounters: (callbacks: Int64, frames: Int64) {
        queue.sync { ring.map { ($0.callbackCount, $0.receivedInputFrames) } ?? finalCounters }
    }

    private func releaseRing() {
        if let ring { finalCounters = (ring.callbackCount, ring.receivedInputFrames) }
        ring = nil
    }

    public init(directory: URL, config: CaptureConfig = .init()) {
        self.directory = directory
        self.config = config
    }

    deinit {
        timer?.cancel()
        rebuild?.cancel()
        if #available(macOS 14.2, *) { (graphStorage as? AudioHardwareGraph)?.stop() }
        _ = try? writer?.finish()
    }

    public var isRunning: Bool { queue.sync { running } }
    public var onError: ((Error) -> Void)? {
        get { queue.sync { errorHandler } }
        set { queue.sync { errorHandler = newValue } }
    }

    public func start() throws {
        try queue.sync {
            trace.record("start context: pid=\(getpid()), mainThread=\(Thread.isMainThread), qos=\(qos_class_self().rawValue)")
            trace.record("start(): microphone=\(AudioPermissions.microphone().rawValue), systemAudio=\(AudioPermissions.systemAudio().rawValue)")
            guard #available(macOS 14.2, *) else { throw CaptureError.invalid("Требуется macOS 14.2 или новее") }
            guard manifest == nil else { throw CaptureError.invalid("Этот объект записи уже использован") }
            guard config.sampleRate == 48_000, (16_000...320_000).contains(config.bitrate) else {
                throw CaptureError.invalid("Требуется 48 кГц и допустимый битрейт AAC")
            }
            guard AudioPermissions.microphone() == .granted else {
                throw CaptureError.permission("Разрешите микрофон для приложения/терминала в Системных настройках → Конфиденциальность и безопасность → Микрофон")
            }
            let audioPermission = AudioPermissions.systemAudio()
            guard audioPermission != .denied, audioPermission != .notDetermined else {
                throw CaptureError.permission("Разрешите запись системного звука в Системных настройках → Конфиденциальность и безопасность → Запись экрана и системного звука")
            }
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for filename in ["capture.json", "mic.aac", "system.aac", "mic.m4a", "system.m4a", EncodingInfo.filename] {
                guard !fm.fileExists(atPath: directory.appendingPathComponent(filename).path) else {
                    throw CaptureError.invalid("Каталог уже содержит запись: \(filename)")
                }
            }
            let initial = CaptureManifest(status: "recording", startedAt: Date(), endedAt: nil, sampleRate: 48_000, frames: 0)
            try initial.save(in: directory)
            manifest = initial
            do {
                let ring = AudioRing()
                self.ring = ring
                let writer = try PairedAudioWriter(directory: directory, config: config, ring: ring)
                self.writer = writer
                writer.start()
                watchdog.start(at: ProcessInfo.processInfo.systemUptime, frames: ring.receivedInputFrames)
                try installGraph()
                running = true
                lastCheckpoint = ProcessInfo.processInfo.systemUptime
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
                timer.setEventHandler { [weak self] in self?.checkpoint() }
                self.timer = timer
                timer.resume()
            } catch {
                trace.record("Первая попытка start() завершилась ошибкой: \(error.localizedDescription)", error: true)
                tearDown()
                _ = try? writer?.finish()
                let frames = writer?.snapshot.frames ?? 0
                writer = nil
                releaseRing()
                if frames == 0 {
                    for filename in ["capture.json", "mic.aac", "system.aac", EncodingInfo.filename] {
                        try? fm.removeItem(at: directory.appendingPathComponent(filename))
                    }
                    manifest = nil
                }
                throw error
            }
        }
    }

    public func stop() throws -> CaptureResult {
        try queue.sync {
            if let completed { return completed }
            guard var manifest else { throw CaptureError.invalid("Запись не запущена") }
            let missingUntil = running && graphStorage == nil ? mach_absolute_time() : nil
            trace.record("stop(): inputFrames=\(ring?.receivedInputFrames ?? 0), callbacks=\(ring?.callbackCount ?? 0)")
            tearDown()
            let frames: Int64?
            if let writer {
                do { frames = try writer.finish(missingUntilHostTime: missingUntil) }
                catch {
                    self.writer = nil
                    releaseRing()
                    throw error
                }
            } else { frames = nil }
            writer = nil
            releaseRing()
            if let frames { manifest.frames = frames }
            try manifest.save(in: directory)
            self.manifest = manifest
            let result = try CaptureRecovery.finalize(directory: directory, manifest: manifest, exactFrames: frames)
            trace.record("Финализация: frames=\(manifest.frames), duration=\(result.durationSec) с")
            completed = result
            return result
        }
    }

    @available(macOS 14.2, *)
    private func installGraph() throws {
        guard let ring else { throw CaptureError.invalid("Нет аудиобуфера") }
        generation += 1
        trace.record("Попытка построения графа №\(generation)")
        let baseline = ring.receivedInputFrames
        let graph = AudioHardwareGraph(ring: ring, generation: generation, queue: queue, trace: trace)
        try graph.start { [weak self] in
            self?.retrySchedule.reset()
            self?.scheduleRebuild()
        }
        graphStorage = graph
        if var manifest {
            manifest.hardwareFormat = graph.hardwareFormat
            try manifest.save(in: directory)
            self.manifest = manifest
        }
        watchdog.graphReady(at: ProcessInfo.processInfo.systemUptime, baseline: baseline)
        retrySchedule.reset()
    }

    private func scheduleRebuild() {
        guard running, #available(macOS 14.2, *) else { return }
        rebuild?.cancel()
        (graphStorage as? AudioHardwareGraph)?.stop()
        graphStorage = nil
        watchdog.graphUnavailable(at: ProcessInfo.processInfo.systemUptime)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            (self.graphStorage as? AudioHardwareGraph)?.stop()
            self.graphStorage = nil
            do { try self.installGraph(); self.rebuild = nil }
            catch {
                self.trace.record("Ошибка пересборки №\(self.generation): \(error.localizedDescription)", error: true)
                self.scheduleRebuild()
            }
        }
        rebuild = work
        let delay = retrySchedule.nextDelay()
        trace.record("Пересборка через \(delay) с, inputFrames=\(ring?.receivedInputFrames ?? 0)")
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func checkpoint() {
        guard running, let writer, var manifest else { return }
        if #available(macOS 14.2, *), let graph = graphStorage as? AudioHardwareGraph, graph.clockRateMismatch {
            clockMismatchCount += 1
            if clockMismatchCount >= 3 {
                fail(CaptureError.invalid("HAL трижды передал PCM не с заявленной частотой: measured=\(graph.measuredSampleRate ?? 0). Запись остановлена, чтобы не сохранять ускоренный звук"))
                return
            }
        }
        if #available(macOS 14.2, *), let graph = graphStorage as? AudioHardwareGraph,
           graph.formatChanged() || ring?.changedFormatGeneration == generation {
            trace.record("Изменился формат/маршрут (проверка без зависимости от UID); пересборка")
            retrySchedule.reset()
            scheduleRebuild()
        }
        let snapshot = writer.snapshot
        if let error = snapshot.error { fail(error); return }
        let now = ProcessInfo.processInfo.systemUptime
        if let reason = watchdog.check(at: now, frames: ring?.receivedInputFrames ?? 0) {
            let detail = trace.lastError ?? "AudioDeviceStart успешен, но IOProc не передаёт кадры"
            fail(CaptureError.invalid("Нет звука от устройств: \(reason.rawValue). Последняя ошибка: \(detail)"))
            return
        }
        guard now - lastCheckpoint >= 5 else { return }
        if #available(macOS 14.2, *), let graph = graphStorage as? AudioHardwareGraph, let measured = graph.measuredSampleRate {
            trace.record("Измеренная частота IO по mHostTime: \(measured) Hz")
            clockMismatchCount = 0
        }
        trace.record("Запись: inputFrames=\(ring?.receivedInputFrames ?? 0), callbacks=\(ring?.callbackCount ?? 0), writtenFrames=\(snapshot.frames)")
        manifest.frames = snapshot.frames
        do {
            try manifest.save(in: directory)
            self.manifest = manifest
            lastCheckpoint = now
        } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        guard running else { return }
        failureReason = error.localizedDescription
        trace.record("Сбой: inputFrames=\(ring?.receivedInputFrames ?? 0), callbacks=\(ring?.callbackCount ?? 0), writtenFrames=\(writer?.snapshot.frames ?? 0)")
        trace.record("Запись остановлена: \(error.localizedDescription)", error: true)
        tearDown()
        do { _ = try writer?.finish() }
        catch { trace.record("Закрытие аудиофайлов: \(error.localizedDescription)", error: true) }
        if var manifest {
            manifest.frames = writer?.snapshot.frames ?? manifest.frames
            do { try manifest.save(in: directory); self.manifest = manifest }
            catch { trace.record("Сохранение capture.json: \(error.localizedDescription)", error: true) }
        }
        writer = nil
        releaseRing()
        let handler = errorHandler
        DispatchQueue.main.async { handler?(error) }
    }

    private func tearDown() {
        running = false
        timer?.cancel()
        timer = nil
        rebuild?.cancel()
        rebuild = nil
        if #available(macOS 14.2, *) { (graphStorage as? AudioHardwareGraph)?.stop() }
        graphStorage = nil
    }
}
