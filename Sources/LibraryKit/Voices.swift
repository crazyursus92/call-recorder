import Foundation

// Клиент `CallRecorder --voices`: один JSON-объект на stdin, один на stdout (CONTRACT.md, «Банк голосов»).
// Имена, пути и ID идут только в теле запроса: ни в аргументах процесса, ни в логах их нет.

public struct VoiceSample: Equatable, Sendable, Identifiable {
    public var recordingID: String
    public var speakerID: String
    public var intervals: [TranscriptInterval]
    public var cleanSeconds: Double
    public var source: String          // manual | confirmed
    public var id: String { recordingID + "/" + speakerID }
}

public struct Person: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var aliases: [String]
    public var recordingCount: Int
    public var samples: [VoiceSample]
    public init(id: String, name: String, aliases: [String] = [], recordingCount: Int = 0, samples: [VoiceSample] = []) {
        self.id = id; self.name = name; self.aliases = aliases; self.recordingCount = recordingCount; self.samples = samples
    }
}

/// Существующий человек, которого сервис предлагает вместо дубликата (`person_exists`).
public struct PersonCandidate: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var aliases: [String]
    public init(id: String, name: String, aliases: [String] = []) { self.id = id; self.name = name; self.aliases = aliases }
}

public enum EmbeddingStatus: String, Equatable, Sendable {
    case ready, needsDiarization = "needs_diarization", insufficientSpeech = "insufficient_speech"
}

public struct AssignOutcome: Equatable, Sendable {
    public var personID: String?
    public var sampleSaved: Bool
    public var embeddingStatus: EmbeddingStatus?
    public var refreshError: String?
}

public struct RefreshItem: Equatable, Sendable {
    public var recordingDir: String
    public var errorCode: String?
    public var errorMessage: String?
}

public struct VoicesFailure: Error, Equatable, Sendable {
    public var code: String
    public var message: String?
    public var candidates: [PersonCandidate] = []

    public init(code: String, message: String? = nil, candidates: [PersonCandidate] = []) {
        self.code = code; self.message = message; self.candidates = candidates
    }

    public var isBusy: Bool { code == "busy" }
    public var isDuplicate: Bool { code == "person_exists" }

    /// Понятный текст для всех кодов контракта; текст сервиса — только для неизвестного кода.
    public var userText: String {
        switch code {
        case "invalid_request": return "Приложение отправило банку голосов неверный запрос. Это ошибка программы: закройте окно и откройте его снова."
        case "invalid_recording": return "Запись недоступна или повреждена."
        case "not_processed": return "Запись ещё не обработана. Сначала нажмите «Расшифровать»."
        case "not_found": return "Человек или говорящий не найден: данные уже изменились. Список обновлён."
        case "busy": return "Запись или банк голосов заняты другой операцией. Подождите немного и повторите."
        case "storage_error": return "Не удалось прочитать или записать банк голосов."
        case "unsupported_schema": return "Банк голосов создан более новой версией приложения. Обновите приложение."
        case "processing_failed": return "Имя сохранено, но обновить расшифровку не удалось."
        case "person_exists": return "Человек с таким именем уже есть."
        case "timeout": return "Банк голосов не ответил вовремя. Повторите попытку."
        case "launch": return "Не удалось запустить банк голосов."
        default:
            if let m = message, !m.isEmpty { return m }
            return "Банк голосов вернул ошибку (\(code))."
        }
    }

    /// Код по коду выхода, если сервис не успел сказать сам (нет валидного JSON).
    static func fromExit(_ status: Int32) -> VoicesFailure {
        switch status {
        case 64: return .init(code: "invalid_request")
        case 66: return .init(code: "invalid_recording")
        case 75: return .init(code: "busy")
        default: return .init(code: "storage_error")
        }
    }
}

public enum VoiceTarget: Equatable, Sendable {
    case person(String)
    case newName(String)
}

public enum VoicesRequest: Equatable, Sendable {
    case list
    case inspect(directory: String)
    case assign(directory: String, speaker: String, target: VoiceTarget, createNew: Bool)
    /// `target == nil`: подтвердить опубликованную гипотезу.
    case confirm(directory: String, speaker: String, target: VoiceTarget?, createNew: Bool)
    case clear(directory: String, speaker: String)
    case rename(person: String, name: String, aliases: [String]?)
    case merge(source: String, target: String)
    case delete(person: String)
    case refresh(directories: [String])

    public static let refreshBatch = 100

    var op: String {
        switch self {
        case .list: return "list"
        case .inspect: return "inspect"
        case .assign: return "assign"
        case .confirm: return "confirm"
        case .clear: return "clear"
        case .rename: return "rename"
        case .merge: return "merge"
        case .delete: return "delete"
        case .refresh: return "refresh"
        }
    }

    public func body() -> Data {
        var o: [String: Any] = ["schema": 1, "op": op]
        func put(_ target: VoiceTarget?) {
            switch target {
            case .person(let id)?: o["person_id"] = id
            case .newName(let n)?: o["name"] = n
            case nil: break
            }
        }
        switch self {
        case .list: break
        case .inspect(let d): o["recording_dir"] = d
        case .assign(let d, let s, let t, let force):
            o["recording_dir"] = d; o["speaker_id"] = s; put(t)
            if force { o["create_new"] = true }
        case .confirm(let d, let s, let t, let force):
            o["recording_dir"] = d; o["speaker_id"] = s; put(t)
            if force { o["create_new"] = true }
        case .clear(let d, let s): o["recording_dir"] = d; o["speaker_id"] = s
        case .rename(let p, let n, let a):
            o["person_id"] = p; o["name"] = n
            if let a { o["aliases"] = a }
        case .merge(let s, let t): o["source_id"] = s; o["target_id"] = t
        case .delete(let p): o["person_id"] = p
        case .refresh(let dirs): o["recording_dirs"] = Array(dirs.prefix(Self.refreshBatch))
        }
        return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
    }
}

public final class VoicesClient: @unchecked Sendable {
    public let executable: URL
    public let environment: [String: String]
    public let timeout: TimeInterval
    public let refreshTimeout: TimeInterval
    static let maxOutput = 4 << 20

    public init(executable: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
                timeout: TimeInterval = 30, refreshTimeout: TimeInterval = 900) {
        self.executable = executable
        self.environment = environment
        self.timeout = timeout
        self.refreshTimeout = refreshTimeout
    }

    // MARK: Типизированные вызовы (всегда вне главного потока)

    public func list() async -> Result<[Person], VoicesFailure> {
        await send(.list).map { r in (r["people"] as? [[String: Any]] ?? []).compactMap(Self.person) }
    }

    public func inspect(directory: URL) async -> Result<[String: EmbeddingStatus], VoicesFailure> {
        await send(.inspect(directory: directory.path)).map { r in
            var out: [String: EmbeddingStatus] = [:]
            for s in r["speakers"] as? [[String: Any]] ?? [] {
                if let id = s["speaker_id"] as? String, let st = (s["embedding_status"] as? String).flatMap(EmbeddingStatus.init) { out[id] = st }
            }
            return out
        }
    }

    public func assign(directory: URL, speaker: String, target: VoiceTarget, createNew: Bool = false) async -> Result<AssignOutcome, VoicesFailure> {
        await send(.assign(directory: directory.path, speaker: speaker, target: target, createNew: createNew)).map(Self.outcome)
    }

    public func confirm(directory: URL, speaker: String, target: VoiceTarget? = nil, createNew: Bool = false) async -> Result<AssignOutcome, VoicesFailure> {
        await send(.confirm(directory: directory.path, speaker: speaker, target: target, createNew: createNew)).map(Self.outcome)
    }

    public func clear(directory: URL, speaker: String) async -> Result<AssignOutcome, VoicesFailure> {
        await send(.clear(directory: directory.path, speaker: speaker)).map(Self.outcome)
    }

    public func rename(person: String, name: String, aliases: [String]? = nil) async -> Result<String?, VoicesFailure> {
        await send(.rename(person: person, name: name, aliases: aliases)).map { $0["person_id"] as? String }
    }

    public func merge(source: String, target: String) async -> Result<String?, VoicesFailure> {
        await send(.merge(source: source, target: target)).map { $0["person_id"] as? String }
    }

    public func delete(person: String) async -> Result<String?, VoicesFailure> {
        await send(.delete(person: person)).map { $0["person_id"] as? String }
    }

    public func refresh(directories: [URL]) async -> Result<[RefreshItem], VoicesFailure> {
        await send(.refresh(directories: directories.map(\.path))).map { r in
            (r["recordings"] as? [[String: Any]] ?? []).compactMap { o in
                guard let dir = o["recording_dir"] as? String else { return nil }
                let err = o["error"] as? [String: Any]
                let text = (o["error"] as? String)
                return RefreshItem(recordingDir: dir, errorCode: err?["code"] as? String ?? text, errorMessage: err?["message"] as? String)
            }
        }
    }

    // MARK: Транспорт

    public func send(_ request: VoicesRequest) async -> Result<[String: Any], VoicesFailure> {
        let body = request.body()
        let limit: TimeInterval = { if case .refresh = request { return refreshTimeout }; return timeout }()
        let exe = executable, env = environment
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: Self.run(executable: exe, environment: env, body: body, timeout: limit))
            }
        }
    }

    static func run(executable: URL, environment: [String: String], body: Data, timeout: TimeInterval) -> Result<[String: Any], VoicesFailure> {
        guard body.count <= 1 << 20 else { return .failure(.init(code: "invalid_request")) }
        let p = Process()
        p.executableURL = executable
        p.arguments = ["--voices"]
        p.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return .failure(.init(code: "launch")) }

        let timedOut = Flag()
        let killer = DispatchWorkItem {
            timedOut.set()
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)

        // Запись на отдельной нити: процесс мог закрыть stdin раньше (ошибка в запросе) — это не наша ошибка.
        let writer = Thread {
            try? stdin.fileHandleForWriting.write(contentsOf: body)
            try? stdin.fileHandleForWriting.close()
        }
        writer.start()

        var output = Data()
        while true {
            guard let chunk = try? stdout.fileHandleForReading.read(upToCount: 64 << 10), !chunk.isEmpty else { break }
            if output.count + chunk.count > maxOutput { p.terminate(); return .failure(.init(code: "storage_error")) }
            output.append(chunk)
        }
        p.waitUntilExit()
        killer.cancel()
        if timedOut.value { return .failure(.init(code: "timeout")) }
        return parse(output: output, exit: p.terminationStatus)
    }

    /// Разбор ответа; вынесен для тестов.
    static func parse(output: Data, exit: Int32) -> Result<[String: Any], VoicesFailure> {
        guard let obj = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else {
            return .failure(exit == 0 ? .init(code: "storage_error") : .fromExit(exit))
        }
        if let schema = obj["schema"] as? Int, schema != 1 { return .failure(.init(code: "unsupported_schema")) }
        if obj["ok"] as? Bool == true { return .success(obj["result"] as? [String: Any] ?? [:]) }
        let e = obj["error"] as? [String: Any]
        guard let code = e?["code"] as? String else { return .failure(.fromExit(exit)) }
        let candidates = (e?["candidates"] as? [[String: Any]] ?? []).compactMap { c -> PersonCandidate? in
            guard let id = c["person_id"] as? String, let name = c["name"] as? String else { return nil }
            return PersonCandidate(id: id, name: name, aliases: c["aliases"] as? [String] ?? [])
        }
        return .failure(.init(code: code, message: e?["message"] as? String, candidates: candidates))
    }

    static func person(_ o: [String: Any]) -> Person? {
        guard let id = o["person_id"] as? String, let name = o["name"] as? String else { return nil }
        let samples = (o["samples"] as? [[String: Any]] ?? []).compactMap { s -> VoiceSample? in
            guard let rec = s["recording_id"] as? String, let spk = s["speaker_id"] as? String else { return nil }
            let intervals = (s["intervals"] as? [[String: Any]] ?? []).compactMap { i -> TranscriptInterval? in
                guard let a = (i["start_sec"] as? NSNumber)?.doubleValue, let b = (i["end_sec"] as? NSNumber)?.doubleValue,
                      a.isFinite, b.isFinite, b > a, a >= 0 else { return nil }
                return TranscriptInterval(start: a, end: b)
            }
            return VoiceSample(recordingID: rec, speakerID: spk, intervals: intervals,
                               cleanSeconds: (s["clean_seconds"] as? NSNumber)?.doubleValue ?? 0, source: s["source"] as? String ?? "confirmed")
        }
        return Person(id: id, name: name, aliases: o["aliases"] as? [String] ?? [],
                      recordingCount: (o["recording_count"] as? NSNumber)?.intValue ?? 0, samples: samples)
    }

    static func outcome(_ r: [String: Any]) -> AssignOutcome {
        AssignOutcome(personID: r["person_id"] as? String, sampleSaved: r["sample_saved"] as? Bool ?? false,
                      embeddingStatus: (r["embedding_status"] as? String).flatMap(EmbeddingStatus.init),
                      refreshError: (r["refresh_error"] as? String) ?? (r["refresh_error"] as? [String: Any]).flatMap { $0["message"] as? String ?? $0["code"] as? String })
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    func set() { lock.lock(); v = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
}
