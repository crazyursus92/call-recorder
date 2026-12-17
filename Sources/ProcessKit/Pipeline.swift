import Foundation
import ProcessingLock
import SpeakerTimelineTypes
import VoiceBank

public protocol ProcessingBackend {
    func installed(_ id: ModelID, revision: String?) throws -> ModelVersion
    func install(_ id: ModelID, revision: String?, report: RunControl) async throws
    func checkModels(report: RunControl) async throws
    func removeModel(_ id: ModelID, revision: String, report: RunControl) throws
    func transcribe(_ file: URL, track: Track, duration: Double, model: ModelVersion,
                    report: RunControl) async throws -> TrackTranscript
    func diarize(_ file: URL, duration: Double, model: ModelVersion, report: RunControl) async throws -> DiarizationCheckpoint
}

public struct RunControl {
    public let check: () throws -> Void
    public let progress: (Double?) -> Void
    public init(check: @escaping () throws -> Void, progress: @escaping (Double?) -> Void) {
        self.check = check; self.progress = progress
    }
}

public enum ProcessingStop: Error { case cancel, pause }

public struct ProcessingProgress: Codable {
    public let schema: Int
    public var at = Date()
    @JSONNull public var stage: String?
    public var status: String
    @JSONNull public var fraction: Double?
    @JSONNull public var error: ProcessingIssue?
    public init(stage: String?, status: String, fraction: Double?, error: ProcessingIssue?) {
        schema = 1; self.stage = stage; self.status = status; self.fraction = fraction; self.error = error
    }
}

public struct ProcessingInvocation: Codable {
    public let arguments: [String]
    public let root: URL
    public let ownerName: String?
    public init(arguments: [String], root: URL, ownerName: String?) {
        self.arguments = arguments; self.root = root; self.ownerName = ownerName
    }
}

public struct RecordingInput {
    private struct Capture: Decodable {
        let status: String
        let startedAt: String
        let sampleRate: Double
        let frames: Int64
    }

    public let directory: URL
    public let duration: Double
    public let startedAt: Date
    public init(_ directory: URL) throws {
        self.directory = directory.resolvingSymlinksInPath()
        let captured = try? ProcessingJSON.read(Capture.self, from: self.directory.appendingPathComponent("capture.json"))
        let iso = ISO8601DateFormatter()
        func parseDate(_ value: String) -> Date? {
            if let date = iso.date(from: value) { return date }
            iso.formatOptions.insert(.withFractionalSeconds)
            return iso.date(from: value)
        }
        guard let captured, captured.status == "finalized", let start = parseDate(captured.startedAt),
              captured.sampleRate == 48_000, captured.frames >= 0 else {
            throw ProcessingIssue("invalid_recording", "Нужна завершённая запись с корректным capture.json.")
        }
        startedAt = start
        duration = Double(captured.frames) / captured.sampleRate
        for track in [Track.mic, .system] {
            let resource = try? file(track).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard resource?.isRegularFile == true, resource?.fileSize ?? 0 > 0 else {
                throw ProcessingIssue("invalid_recording", "Дорожка \(track.rawValue).m4a отсутствует или повреждена.")
            }
        }
    }

    public func file(_ track: Track) -> URL { directory.appendingPathComponent(track.rawValue + ".m4a") }
}

public struct ProcessingCommand {
    public let backend: ProcessingBackend?
    public let check: () throws -> Void
    public let emit: (ProcessingProgress) -> Void
    public init(backend: ProcessingBackend? = nil, check: @escaping () throws -> Void = {},
                emit: @escaping (ProcessingProgress) -> Void) {
        self.backend = backend; self.check = check; self.emit = emit
    }

    public func run(_ invocation: ProcessingInvocation) async -> Int32 {
        do {
            let args = invocation.arguments
            if let command = args.first, Self.modelCommands.contains(command) {
                try await manageModels(command, args: args)
            } else {
                let options = try Options(args)
                let input = try RecordingInput(options.directory)
                let lock = try RecordingProcessingLock(directory: input.directory)
                defer { withExtendedLifetime(lock) {} }
                // Миграция или очистка могла начаться до получения блокировки.
                let lockedInput = try RecordingInput(input.directory)
                try await process(lockedInput, options: options, root: invocation.root, ownerName: invocation.ownerName)
            }
            notify(nil, "succeeded", 1)
            return 0
        } catch {
            let result = outcome(error)
            notify(nil, result.status, nil, result.issue)
            return result.code
        }
    }

    public static let modelCommands: Set<String> = ["--install-model", "--check-models", "--remove-model"]

    private func manageModels(_ command: String, args: [String]) async throws {
        let stage = String(command.dropFirst(2))
        notify(stage, "running")
        let report = control(stage)
        do {
            try report.check()
            switch command {
            case "--check-models":
                guard args.count == 1 else { throw ProcessingIssue("usage", "--check-models не принимает аргументы.") }
                try await requireBackend().checkModels(report: report)
            case "--install-model":
                guard args.count == 2 || (args.count == 4 && args[2] == "--revision"),
                      let id = ModelID(rawValue: args[1]) else { throw ModelPackages.badVersion() }
                let revision = args.count == 4 ? args[3] : nil
                _ = try ModelPackages.installationVersion(id, revision: revision)
                try await requireBackend().install(id, revision: revision, report: report)
            default:
                guard args.count == 3, let id = ModelID(rawValue: args[1]),
                      ModelPackages.version(id, args[2]) != nil else { throw ModelPackages.badVersion() }
                try requireBackend().removeModel(id, revision: args[2], report: report)
            }
            notify(stage, "succeeded", 1)
        } catch {
            let problem: Error
            do {
                try report.check()
                problem = modelFailure(error, command: command)
            } catch {
                problem = error
            }
            let result = outcome(problem)
            notify(stage, result.status, nil, result.issue)
            throw problem
        }
    }

    private func modelFailure(_ error: Error, command: String) -> Error {
        if error is ProcessingStop || error is CancellationError || error is RecordingProcessingLock.Failure {
            return error
        }
        let issue = error as? ProcessingIssue
        if let issue, ["usage", "model_busy", "model_missing"].contains(issue.code) { return issue }
        switch command {
        case "--check-models":
            return ProcessingIssue("model_check", issue?.message ??
                "Не удалось проверить модели. Проверьте подключение к интернету и доступ к каталогу моделей.")
        case "--install-model":
            return ProcessingIssue("model_install", issue?.message ??
                "Не удалось установить модель. Проверьте подключение к интернету, место на диске и доступ к каталогу моделей.")
        default:
            return ProcessingIssue("model_remove", issue?.message ?? "Не удалось удалить комплект модели с диска.")
        }
    }

    func reidentifyLocked(_ input: RecordingInput, root: URL, ownerName: String?) async throws {
        let options = try Options(["--process", input.directory.path, "--from-stage", "identify"])
        try await process(input, options: options, root: root, ownerName: ownerName)
    }

    func markIdentityPending(_ input: RecordingInput) throws {
        let directory = input.directory
        let work = directory.appendingPathComponent(".processing", isDirectory: true)
        let prerequisites: [ProcessingStage] = [.transcribeMic, .transcribeSystem, .diarize]
        guard var state = try Self.readState(in: directory),
              try prerequisites.allSatisfy({ stage in
                  guard state[stage].status == .succeeded else { return false }
                  return try valid(stage, checkpoint: {
                      work.appendingPathComponent($0.rawValue + ".json")
                  }, published: nil)
              }) else { throw ProcessingIssue("not_processed", "Сначала завершите расшифровку и диаризацию.") }
        for stage in [ProcessingStage.identify, .export] {
            state[stage].status = .pending
            state[stage].error = nil
        }
        state.revision += 1
        state.updatedAt = Date()
        try ProcessingJSON.write(state, to: directory.appendingPathComponent("processing.json"))
    }

    private func process(_ input: RecordingInput, options: Options, root: URL, ownerName: String?) async throws {
        let directory = input.directory
        let work = directory.appendingPathComponent(".processing", isDirectory: true)
        let stateURL = directory.appendingPathComponent("processing.json")
        let json = directory.appendingPathComponent("transcript.json")
        let markdown = directory.appendingPathComponent("transcript.md")
        let stages = ProcessingStage.executable
        let saved = try Self.readState(in: directory)
        var state = saved ?? ProcessingState()
        if saved == nil { state.asrModel = ModelDisk(root: root).selectedASR }
        let published: Transcript? = try readPublished(json)
        let fm = FileManager.default
        if let published { try repairMarkdown(published, at: markdown) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let checkpoint: (ProcessingStage) -> URL = { work.appendingPathComponent($0.rawValue + ".json") }

        func save() throws {
            state.revision += 1
            state.updatedAt = Date()
            try ProcessingJSON.write(state, to: stateURL)
        }
        func reset(from index: Int) {
            for stage in stages[index...] {
                state[stage].status = .pending
                state[stage].error = nil
            }
        }

        let first = try stages.firstIndex { stage in
            guard state[stage].status == .succeeded else { return true }
            return try !valid(stage, checkpoint: checkpoint, published: published)
        }
        if let model = options.model, model != state.asrModel,
           state[.transcribeMic].attempts > 0, options.from != .transcribeMic {
            throw ProcessingIssue("usage", "Для смены модели начните с --from-stage transcribe-mic.")
        }
        if let selected = options.from, let index = stages.firstIndex(of: selected) {
            if let first, index > first {
                throw ProcessingIssue("usage", "Сначала запустите этап \(stages[first].rawValue).")
            }
            if let model = options.model { state.asrModel = model }
            else if selected == .transcribeMic, saved != nil { state.asrModel = ModelDisk(root: root).selectedASR }
            reset(from: index)
            try save()
        } else if let model = options.model {
            state.asrModel = model
        }

        guard let start = options.from.flatMap({ stages.firstIndex(of: $0) }) ?? first else { return }
        if stages[start...].contains(where: { state[$0].status == .succeeded }) {
            reset(from: start)
            try save()
        }

        for stage in stages[start...] {
            do {
                try check()
                let models = try models(for: stage, state: state)
                state[stage].status = .running
                state[stage].attempts += 1
                state[stage].startedAt = Date()
                state[stage].finishedAt = nil
                state[stage].error = nil
                state[stage].models = models
                try save()
                notify(stage.rawValue, "running")
                let report = control(stage.rawValue)
                switch stage {
                case .transcribeMic, .transcribeSystem:
                    let track: Track = stage == .transcribeMic ? .mic : .system
                    guard let model = models["asr"] else { throw ProcessingIssue("internal", "Не выбрана модель Whisper.") }
                    let data = try await requireBackend().transcribe(input.file(track), track: track, duration: input.duration,
                                                           model: model, report: report)
                    try check()
                    try ProcessingJSON.write(data, to: checkpoint(stage))
                case .diarize:
                    guard let model = models["diarizer"] else { throw ProcessingIssue("internal", "Не выбрана модель диаризации.") }
                    let result = try await requireBackend().diarize(input.file(.system), duration: input.duration,
                                                          model: model, report: report)
                    try check()
                    try ProcessingJSON.writePrivate(result, to: checkpoint(stage))
                case .identify:
                    let mic = try ProcessingJSON.read(TrackTranscript.self, from: checkpoint(.transcribeMic))
                    let system = try ProcessingJSON.read(TrackTranscript.self, from: checkpoint(.transcribeSystem))
                    let diarization = try DiarizationCheckpoint.read(from: checkpoint(.diarize))
                    let speakers = try? ProcessingJSON.read(SpeakerDocument.self, from: directory.appendingPathComponent("speakers.json"))
                    let voices = try VoiceBank(root: root).snapshot(recordingId: directory.lastPathComponent, model: diarization.voiceModel)
                    let overrides = try VoiceReconciliation.project(in: directory, snapshot: voices)
                    let hypotheses = diarization.embeddings.reduce(into: [String: VoiceHypothesis]()) { result, embedding in
                        result[embedding.speakerId] = VoiceHypothesis(match: voices.match(embedding), cleanSeconds: embedding.cleanSeconds)
                    }
                    let transcript = TranscriptBuilder.build(mic: mic, system: system, clusters: diarization.clusters,
                        screen: speakers?.schema == 1 ? speakers?.samples ?? [] : [], ownerName: ownerName,
                        overrides: overrides, voiceHypotheses: hypotheses)
                    try check()
                    try ProcessingJSON.write(transcript, to: checkpoint(stage))
                case .export:
                    let transcript = try ProcessingJSON.read(Transcript.self, from: checkpoint(.identify))
                    try check()
                    try ProcessingJSON.write(transcript, to: json)
                    try repairMarkdown(transcript, at: markdown)
                case .llm: break
                }
                state[stage].status = .succeeded
                state[stage].finishedAt = Date()
                try save()
                notify(stage.rawValue, "succeeded", 1)
            } catch {
                let result = outcome(error)
                let wasRunning = state[stage].status == .running
                switch result.status {
                case "blocked": state[stage].status = .blocked
                case "cancelled": state[stage].status = .cancelled
                case "interrupted": state[stage].status = .pending
                default: state[stage].status = result.code == 75 ? .pending : .failed
                }
                if wasRunning { state[stage].finishedAt = Date() }
                state[stage].error = result.issue
                try save()
                notify(stage.rawValue, state[stage].status.rawValue, nil, result.issue)
                throw error
            }
        }
    }

    /// Начальное состояние «ожидает» для завершённой записи. Существующее состояние не меняется.
    public static func prepare(_ directory: URL, model: ModelID = .turbo) throws {
        let input = try RecordingInput(directory)
        let lock = try RecordingProcessingLock(directory: input.directory)
        defer { withExtendedLifetime(lock) {} }
        guard try readState(in: input.directory) == nil else { return }
        var state = ProcessingState()
        state.asrModel = model
        try ProcessingJSON.write(state, to: input.directory.appendingPathComponent("processing.json"))
    }

    public static func readState(in directory: URL) throws -> ProcessingState? {
        let url = directory.appendingPathComponent("processing.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        try requireSchema(data)
        let state = try ProcessingJSON.decode(ProcessingState.self, from: data)
        guard ProcessingStage.allCases.allSatisfy({ state.stages[$0.rawValue] != nil }),
              state.asrModel != .diarizer, (0..<Int.max).contains(state.revision),
              state.stages.values.allSatisfy({ (0..<Int.max).contains($0.attempts) }) else {
            throw ProcessingIssue("state_invalid", "Некорректное состояние обработки.")
        }
        return state
    }

    private struct Version: Decodable { let schema: Int }
    private static func requireSchema(_ data: Data) throws {
        guard try ProcessingJSON.decode(Version.self, from: data).schema == 1 else {
            throw ProcessingIssue("schema", "Версия схемы обработки не поддерживается.")
        }
    }

    private func readPublished(_ url: URL) throws -> Transcript? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        if let version = try? ProcessingJSON.decode(Version.self, from: data), version.schema != 1 {
            throw ProcessingIssue("schema", "Версия схемы расшифровки не поддерживается.")
        }
        return try? ProcessingJSON.decode(Transcript.self, from: data)
    }

    private func valid(_ stage: ProcessingStage, checkpoint: (ProcessingStage) -> URL, published: Transcript?) throws -> Bool {
        switch stage {
        case .transcribeMic, .transcribeSystem:
            return (try? ProcessingJSON.read(TrackTranscript.self, from: checkpoint(stage))) != nil
        case .diarize:
            do {
                _ = try DiarizationCheckpoint.read(from: checkpoint(stage))
                return true
            } catch let issue as ProcessingIssue where issue.code == "unsupported_schema" {
                throw issue
            } catch { return false }
        case .identify:
            return (try? ProcessingJSON.read(Transcript.self, from: checkpoint(stage)))?.schema == 1
        case .export: return published?.schema == 1
        case .llm: return false
        }
    }

    private func repairMarkdown(_ transcript: Transcript, at url: URL) throws {
        let desired = Data(TranscriptBuilder.markdown(transcript).utf8)
        if (try? Data(contentsOf: url)) != desired { try desired.write(to: url, options: .atomic) }
    }

    public struct ModelRequirement: Hashable {
        public let id: ModelID
        public let revision: String?
    }

    public static func requiredModel(for stage: ProcessingStage, state: ProcessingState) -> ModelRequirement? {
        switch stage {
        case .transcribeMic: return .init(id: state.asrModel, revision: nil)
        case .transcribeSystem:
            let mic = state[.transcribeMic].models["asr"]
            return .init(id: mic?.id ?? state.asrModel, revision: mic?.revision)
        case .diarize: return .init(id: .diarizer, revision: nil)
        default: return nil
        }
    }

    private func models(for stage: ProcessingStage, state: ProcessingState) throws -> [String: ModelVersion] {
        guard let required = Self.requiredModel(for: stage, state: state) else { return [:] }
        let model = try requireBackend().installed(required.id, revision: required.revision)
        return [stage == .diarize ? "diarizer" : "asr": model]
    }

    private func requireBackend() throws -> ProcessingBackend {
        guard let backend else { throw ProcessingIssue("runtime_missing", "Для этого этапа нужна библиотека обработки.") }
        return backend
    }

    private func control(_ stage: String) -> RunControl {
        RunControl(check: { try check(); try Task.checkCancellation() }, progress: { fraction in
            notify(stage, "running", fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil })
        })
    }

    private func notify(_ stage: String?, _ status: String, _ fraction: Double? = nil, _ issue: ProcessingIssue? = nil) {
        emit(ProcessingProgress(stage: stage, status: status, fraction: fraction, error: issue))
    }

    private func outcome(_ error: Error) -> (code: Int32, status: String, issue: ProcessingIssue) {
        if error is CancellationError { return outcome(ProcessingStop.cancel) }
        if let stop = error as? ProcessingStop {
            switch stop {
            case .cancel: return (130, "cancelled", ProcessingIssue("cancelled", "Обработка отменена."))
            case .pause: return (143, "interrupted", ProcessingIssue("interrupted", "Обработка приостановлена."))
            }
        }
        if let lock = error as? RecordingProcessingLock.Failure, lock == .busy {
            return (75, "failed", ProcessingIssue("busy", "Каталог уже занят другим процессом."))
        }
        if let issue = error as? ProcessingIssue {
            switch issue.code {
            case "usage": return (64, "failed", issue)
            case "invalid_recording": return (66, "failed", issue)
            case "model_missing": return (69, "blocked", issue)
            default: return (1, "failed", issue)
            }
        }
        return (1, "failed", ProcessingIssue("processing_failed", "Ошибка обработки или записи файлов (\((error as NSError).code))."))
    }
}

private struct Options {
    let directory: URL
    var model: ModelID?
    var from: ProcessingStage?
    init(_ args: [String]) throws {
        let usage = ProcessingIssue("usage", "Ожидается --process <dir> [--model <id>] [--from-stage <stage>].")
        guard args.count >= 2, args.first == "--process", !args[1].isEmpty,
              (args.count - 2).isMultiple(of: 2), !args[1].hasPrefix("--") else { throw usage }
        directory = URL(fileURLWithPath: args[1], isDirectory: true)
        for index in stride(from: 2, to: args.count, by: 2) {
            let value = args[index + 1]
            switch args[index] {
            case "--model" where model == nil:
                guard let id = ModelID(rawValue: value), id != .diarizer,
                      ModelPackages.bundled(id) != nil || ModelPackages.isNew(id) else { throw usage }
                model = id
            case "--from-stage" where from == nil:
                guard let stage = ProcessingStage(rawValue: value), stage != .llm else { throw usage }
                from = stage
            default: throw usage
            }
        }
    }
}
