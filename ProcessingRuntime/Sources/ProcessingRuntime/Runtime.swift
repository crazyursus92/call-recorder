import Darwin
import FluidAudio
import Foundation
import ModelInstallKit
import ProcessKit
import WhisperKit
import VoiceBank

@_cdecl("callrecRunProcessing")
public func callrecRunProcessing(_ json: UnsafePointer<CChar>) -> Int32 {
    guard let invocation = try? ProcessingJSON.decode(ProcessingInvocation.self, from: Data(String(cString: json).utf8)) else {
        return 64
    }
    let outputDescriptor = dup(STDOUT_FILENO)
    guard outputDescriptor >= 0 else { return 1 }
    // stdout остаётся чистым JSONL даже при сообщениях сторонних движков.
    dup2(STDERR_FILENO, STDOUT_FILENO)
    let output = FileHandle(fileDescriptor: outputDescriptor, closeOnDealloc: true)
    AppLogger.minimumLevel = .warning
    if invocation.arguments.first == "--process" { setpriority(PRIO_PROCESS, 0, 10) }
    let signals = WorkerSignals()
    let done = DispatchSemaphore(value: 0)
    let result = ExitCode()
    let job = Task.detached(priority: .utility) {
        let backend = RuntimeBackend(store: ModelStore(root: invocation.root))
        let command = ProcessingCommand(backend: backend, check: signals.check) { event in
            guard var data = try? ProcessingJSON.encode(event) else { return }
            data.append(0x0a)
            try? output.write(contentsOf: data)
        }
        let code = await command.run(invocation)
        result.set(code)
        done.signal()
    }
    signals.onStop { job.cancel() }
    done.wait()
    return result.get()
}

private final class ExitCode: @unchecked Sendable {
    private let lock = NSLock()
    private var code: Int32 = 1
    func set(_ value: Int32) { lock.withLock { code = value } }
    func get() -> Int32 { lock.withLock { code } }
}

private final class WorkerSignals: @unchecked Sendable {
    private let lock = NSLock()
    private var stop: ProcessingStop?
    private var handler: (() -> Void)?
    private var sources: [DispatchSourceSignal] = []

    init() {
        let queue = DispatchQueue(label: "org.aozhiganov.callrecorder.process-signals", qos: .utility)
        for (number, reason) in [(SIGINT, ProcessingStop.cancel), (SIGTERM, ProcessingStop.pause)] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [weak self] in self?.receive(reason) }
            sources.append(source)
            source.resume()
        }
    }

    deinit { sources.forEach { $0.cancel() } }

    private func receive(_ reason: ProcessingStop) {
        let callback = lock.withLock {
            if stop == nil { stop = reason }
            return handler
        }
        callback?()
    }

    func onStop(_ handler: @escaping () -> Void) {
        let stopped = lock.withLock {
            self.handler = handler
            return stop != nil
        }
        if stopped { handler() }
    }

    func check() throws {
        if let stop = lock.withLock({ stop }) { throw stop }
    }
}

private final class RuntimeBackend: ProcessingBackend {
    let store: ModelStore
    private var modelLocks: [ModelUseLock] = []
    private var whisper: (version: ModelVersion, kit: WhisperKit)?
    init(store: ModelStore) { self.store = store }

    func installed(_ id: ModelID, revision: String?) throws -> ModelVersion {
        let (model, lock) = try store.acquire(id, revision: revision)
        modelLocks.append(lock)
        return model
    }

    func install(_ id: ModelID, revision: String?, report: RunControl) async throws {
        try await store.install(id, revision: revision, report: report) { folder, id in
            if id != .diarizer {
                _ = try await AutoTokenizerWrapper.from(modelFolder: folder.appendingPathComponent("tokenizer"))
            }
        }
    }

    func checkModels(report: RunControl) async throws { try await store.checkModels(report: report) }

    func removeModel(_ id: ModelID, revision: String, report: RunControl) throws {
        try store.remove(id, revision: revision, report: report)
    }

    private func modelFolder(_ model: ModelVersion) throws -> URL {
        guard let folder = store.disk.folder(model.id, revision: model.revision) else {
            throw ProcessingIssue("model_missing", "Не найдена версия модели \(model.id.rawValue).")
        }
        return folder
    }

    func transcribe(_ file: URL, track: Track, duration: Double, model: ModelVersion,
                    report: RunControl) async throws -> TrackTranscript {
        do {
            return try await transcribeTrack(file, track: track, duration: duration, model: model, report: report)
        } catch {
            try report.check()
            if case MLMultiArrayCreationError.pixelBufferFailed = error {
                throw ProcessingIssue("asr_pixel_buffer", "WhisperKit не смог выделить буфер Core ML для дорожки \(track.rawValue).")
            }
            if let issue = error as? ProcessingIssue { throw issue }
            throw ProcessingIssue("asr_failed", "Ошибка расшифровки дорожки \(track.rawValue) (\(type(of: error))).")
        }
    }

    private func transcribeTrack(_ file: URL, track: Track, duration: Double, model: ModelVersion,
                                 report: RunControl) async throws -> TrackTranscript {
        var segments: [TranscriptSegment] = []
        var speech: [SpeechInterval] = []
        var languageWeights: [String: Double] = [:]
        let generation = track.rawValue + "-" + UUID().uuidString.lowercased()
        let frameSec = 0.05
        let vad = EnergyVAD(frameLength: Float(frameSec), frameOverlap: 0.015, energyThreshold: 0.012)
        guard duration > 0 else { return TrackTranscript(language: "und", segments: [], speech: []) }
        let reader = try RecordingAudio(file)
        var from = 0.0
        while from < duration {
            try report.check()
            let to = min(duration, from + 300)
            let offset = max(0, from - 1.5)
            let limit = min(duration, to + 1.5)
            let samples = try reader.read(from: offset, to: limit, report: report)
            guard !samples.isEmpty else { throw ProcessingIssue("invalid_recording", "Пустая дорожка \(track.rawValue).") }
            let activity = vad.voiceActivity(in: samples).enumerated().compactMap { index, voiced -> SpeechInterval? in
                guard voiced else { return nil }
                let start = max(from, offset + Double(index) * frameSec)
                let end = min(to, offset + Double(index + 1) * frameSec)
                return end > start ? SpeechInterval(start, end) : nil
            }
            speech += activity
            if !activity.isEmpty {
                let kit = try await whisperKit(model, vad: vad)
                // Встроенный VAD повторяет детекцию внутри чанков и возвращает один язык на чанк.
                // Задаём язык из отдельной детекции до того, как декодер заполнит prompt.
                let probe = WhisperLanguage.sample(in: samples, speech: TranscriptBuilder.merge(activity), offset: offset)
                let detected = try await kit.detectLangauge(audioArray: probe)
                try report.check()
                let acoustic = WhisperLanguage.detected(from: detected.langProbs)
                let options = DecodingOptions(language: acoustic, temperature: 0, temperatureFallbackCount: 0,
                    detectLanguage: acoustic == nil,
                    skipSpecialTokens: true, wordTimestamps: true, concurrentWorkerCount: 1, chunkingStrategy: .vad)
                let result = try await kit.transcribe(audioArray: samples, decodeOptions: options, callback: { _ in
                    (try? report.check()) != nil
                })
                try report.check()
                let language = WhisperLanguage.result(acoustic: acoustic, text: result.map(\.text).joined(separator: " "))
                for item in result {
                    for segment in item.segments {
                        guard let bounds = bounds(start: segment.start, end: segment.end, offset: offset,
                                                  floor: 0, ceiling: limit) else { continue }
                        let midpoint = (bounds.startSec + bounds.endSec) / 2
                        guard midpoint >= from, midpoint < to else { continue }
                        let words = (segment.words ?? []).compactMap { word -> TranscriptWord? in
                            guard let span = self.bounds(start: word.start, end: word.end, offset: offset,
                                                         floor: bounds.startSec, ceiling: bounds.endSec) else { return nil }
                            let probability = Double(word.probability)
                            return TranscriptWord(text: word.word, start: span.startSec, end: span.endSec,
                                                  confidence: probability.isFinite ? min(1, max(0, probability)) : nil)
                        }
                        let score = exp(Double(segment.avgLogprob))
                        let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        segments.append(TranscriptSegment(id: generation + "-" + String(segments.count),
                            start: bounds.startSec, end: bounds.endSec, track: track, text: text,
                            words: words, confidence: score.isFinite ? min(1, max(0, score)) : nil))
                        if language != "und" {
                            languageWeights[language, default: 0] += bounds.endSec - bounds.startSec
                        }
                    }
                }
            }
            from = to
            report.progress(to / duration)
        }
        let language = languageWeights.sorted { (-$0.value, $0.key) < (-$1.value, $1.key) }.first?.key ?? "und"
        return TrackTranscript(language: language, segments: segments, speech: speech)
    }

    private func whisperKit(_ model: ModelVersion, vad: EnergyVAD) async throws -> WhisperKit {
        if let whisper, whisper.version == model { return whisper.kit }
        let folder = try modelFolder(model)
        let tokenizer = try await LocalWhisperTokenizer(at: folder.appendingPathComponent("tokenizer"))
        let kit = try await WhisperKit(WhisperKitConfig(modelFolder: folder.appendingPathComponent("coreml").path,
            voiceActivityDetector: vad, verbose: false, logLevel: .error, prewarm: false, load: false, download: false))
        kit.tokenizer = tokenizer
        kit.textDecoder.isModelMultilingual = true
        try await kit.loadModels()
        whisper = (model, kit)
        return kit
    }

    func diarize(_ file: URL, duration: Double, model: ModelVersion, report: RunControl) async throws -> DiarizationCheckpoint {
        if let whisper { await whisper.kit.unloadModels(); self.whisper = nil }
        guard duration > 0 else { return DiarizationCheckpoint(clusters: [], model: model) }
        do {
            try report.check()
            ModelHub.offlineMode = true
            var config = OfflineDiarizerConfig.default
            config.segmentation.batchSize = 8
            config.embedding.batchSize = 8
            config.exposeChunkEmbeddings = true
            let manager = OfflineDiarizerManager(config: config)
            manager.initialize(models: try await OfflineDiarizerModels.load(from: modelFolder(model)))
            let audio = try RecordingAudio(file).read(from: 0, to: duration, report: report)
            guard !audio.isEmpty else { throw ProcessingIssue("invalid_recording", "Пустая дорожка system.") }
            try report.check()
            let result = try await manager.process(audio: audio) { done, total in
                if total > 0 { report.progress(0.65 * Double(done) / Double(total)) }
            }
            try report.check()
            let turns = result.segments.compactMap { turn -> (String, SpeechInterval)? in
                let start = max(0, Double(turn.startTimeSeconds))
                let end = min(duration, Double(turn.endTimeSeconds))
                return start.isFinite && end.isFinite && start < end ? (turn.speakerId, SpeechInterval(start, end)) : nil
            }
            let groups = Dictionary(grouping: turns, by: { $0.0 })
            let generation = "s-" + UUID().uuidString.lowercased()
            let clusters = groups.keys.sorted().enumerated().map { index, key in
                let intervals = TranscriptBuilder.merge(groups[key, default: []].map { $0.1 })
                return ClusterVoices.Cluster(engineID: key, speaker: TranscriptSpeaker(
                    id: "\(generation)-\(index + 1)", track: .system, intervals: intervals))
            }
            var embeddings = try ClusterVoices.select(clusters: clusters, chunks: result.chunkEmbeddings ?? [], audio: audio, report: report)
            let fallback = ClusterVoices.fallbackSpans(clusters: clusters, excluding: embeddings, audio: audio)
            if !fallback.isEmpty {
                try report.check()
                let vectors = try? await manager.embedSpans(audioSource: ArrayAudioSampleSource(samples: audio),
                    spans: fallback.map { $0.interval.startSec..<$0.interval.endSec })
                try report.check()
                embeddings += zip(fallback, vectors ?? []).compactMap { item, samples in
                    let interval = VoiceInterval(start: item.interval.startSec, end: item.interval.endSec)
                    guard let vector = VoiceEmbedding.centroid([samples]) else { return nil }
                    let result = VoiceEmbedding(speakerId: item.id, cleanSeconds: interval.duration, intervals: [interval], vector: vector)
                    return result.isUsable ? result : nil
                }
            }
            return DiarizationCheckpoint(clusters: clusters.map(\.speaker), model: model, embeddings: embeddings)
        } catch OfflineDiarizationError.noSpeechDetected {
            try report.check()
            return DiarizationCheckpoint(clusters: [], model: model)
        } catch {
            try report.check()
            if let issue = error as? ProcessingIssue { throw issue }
            throw ProcessingIssue("diarization_failed", "Ошибка разделения говорящих (\((error as NSError).code)).")
        }
    }

    private func bounds(start: Float, end: Float, offset: Double, floor: Double, ceiling: Double) -> SpeechInterval? {
        guard start.isFinite, end.isFinite else { return nil }
        let begin = max(floor, offset + Double(start)), finish = min(ceiling, offset + Double(end))
        return begin < finish ? SpeechInterval(begin, finish) : nil
    }
}
