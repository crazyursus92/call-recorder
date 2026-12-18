import Foundation
import ProcessingLock
import VoiceBank

public struct VoiceCommand {
    private struct Request: Decodable {
        let schema: Int
        let op: String
        var recordingDir: String?
        var recordingDirs: [String]?
        var speakerId: String?
        var personId: String?
        var name: String?
        var aliases: [String]?
        var createNew: Bool?
        var sourceId: String?
        var targetId: String?
    }

    private struct Issue: Codable, Equatable {
        let code: String
        let message: String
        var candidates: [VoiceCandidate]?
    }

    private struct SpeakerStatus: Codable {
        let speakerId: String
        let embeddingStatus: String
    }

    private struct Refreshed: Codable {
        let recordingDir: String
        @JSONNull var error: Issue?
    }

    private struct EditResult: Codable {
        @JSONNull var personId: String?
        let sampleSaved: Bool
        let embeddingStatus: String
        @JSONNull var refreshError: Issue?
    }

    private struct PersonResult: Codable { let personId: String }
    private struct PeopleResult: Codable { let people: [VoicePersonSummary] }
    private struct SpeakersResult: Codable { let speakers: [SpeakerStatus] }
    private struct RefreshResult: Codable { let recordings: [Refreshed] }

    private struct Response<Result: Encodable>: Encodable {
        let schema = 1
        let ok: Bool
        let result: Result?
        let error: Issue?
        enum CodingKeys: String, CodingKey { case schema, ok, result, error }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(schema, forKey: .schema)
            try c.encode(ok, forKey: .ok)
            try c.encode(result, forKey: .result)
            try c.encode(error, forKey: .error)
        }
    }

    public static let maxRequestBytes = 1_048_576
    private let root: URL
    private let ownerName: String?
    private let recordingFolders: [URL]
    private var bank: VoiceBank { VoiceBank(root: root) }
    private var processing: ProcessingCommand { ProcessingCommand(emit: { _ in }) }

    public init(root: URL, ownerName: String?, recordingFolders: [URL] = []) {
        self.root = root; self.ownerName = ownerName; self.recordingFolders = recordingFolders
    }

    /// Изменили ли люди после команды (нужно пересобрать карточки и отправить копию).
    public static func changesPeople(_ input: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
              let op = object["op"] as? String else { return false }
        return ["assign", "confirm", "clear", "rename", "merge", "delete"].contains(op)
    }

    /// Карточки людей после изменения. Ошибка файлов не отменяет уже сохранённое в банке.
    private func syncPeople(moved: [String: String] = [:]) {
        _ = try? PeopleFiles(root: root, recordingFolders: recordingFolders).sync(movedNotes: moved)
    }

    public func run(_ input: Data) async -> (code: Int32, response: Data) {
        do {
            guard input.count <= Self.maxRequestBytes,
                  let request = try? ProcessingJSON.decode(Request.self, from: input) else { throw VoiceBankError.invalid }
            guard request.schema == 1 else {
                throw ProcessingIssue("unsupported_schema", "Версия протокола банка голосов не поддерживается.")
            }
            switch request.op {
            case "list":
                return try success(PeopleResult(people: bank.list()))
            case "inspect":
                let input = try recording(request.recordingDir)
                let lock = try RecordingProcessingLock(directory: input.directory)
                defer { withExtendedLifetime(lock) {} }
                let cached = try diarization(input)
                return try success(SpeakersResult(speakers: cached.clusters.map {
                    SpeakerStatus(speakerId: $0.id, embeddingStatus: status(cached, id: $0.id))
                }))
            case "assign", "confirm", "clear":
                let result = try await edit(request)
                syncPeople()
                return try success(result)
            case "rename":
                let id = try bank.rename(personId: required(request.personId), name: required(request.name), aliases: request.aliases)
                syncPeople()
                return try success(PersonResult(personId: id))
            case "merge":
                let source = try required(request.sourceId)
                let id = try bank.merge(sourceId: source, targetId: required(request.targetId))
                syncPeople(moved: source == id ? [:] : [source: id])
                return try success(PersonResult(personId: id))
            case "delete":
                let id = try bank.delete(personId: required(request.personId))
                syncPeople()
                return try success(PersonResult(personId: id))
            case "refresh":
                guard let paths = request.recordingDirs, !paths.isEmpty, paths.count <= 100,
                      Set(paths).count == paths.count else { throw VoiceBankError.invalid }
                var recordings: [Refreshed] = []
                for path in paths {
                    do {
                        let input = try recording(path)
                        let lock = try RecordingProcessingLock(directory: input.directory)
                        defer { withExtendedLifetime(lock) {} }
                        _ = try diarization(input)
                        try await processing.reidentifyLocked(input, root: root, ownerName: ownerName)
                        recordings.append(Refreshed(recordingDir: path, error: nil))
                    } catch {
                        recordings.append(Refreshed(recordingDir: path, error: issue(error).issue))
                    }
                }
                return try success(RefreshResult(recordings: recordings))
            default: throw VoiceBankError.invalid
            }
        } catch {
            let failure = issue(error)
            let response = (try? ProcessingJSON.encode(Response<String>(ok: false, result: nil, error: failure.issue)))
                ?? Data(#"{"schema":1,"ok":false,"result":null,"error":{"code":"processing_failed","message":"Ошибка обработки."}}"#.utf8)
            return (failure.code, response)
        }
    }

    private func edit(_ request: Request) async throws -> EditResult {
        let input = try recording(request.recordingDir)
        let lock = try RecordingProcessingLock(directory: input.directory)
        defer { withExtendedLifetime(lock) {} }
        let cached = try diarization(input)
        let speakerId = try required(request.speakerId)
        guard let cluster = cached.clusters.first(where: { $0.id == speakerId }) else { throw VoiceBankError.notFound }
        let selection = try selection(request, recording: input, speakerId: speakerId)
        let embedding = request.op == "clear" ? nil : cached.embeddings.first { $0.speakerId == speakerId }
        // Предварительная запись pending безопасна при обрыве, а проверка тёзок уже сделана в транзакции.
        let id = try bank.assign(recordingId: input.directory.lastPathComponent, speakerId: speakerId,
                                 intervals: cluster.intervals.map { VoiceInterval(start: $0.startSec, end: $0.endSec) },
                                 selection: selection, embedding: embedding, model: cached.voiceModel,
                                 origin: request.op == "confirm" ? .confirmed : .manual) {
            try processing.markIdentityPending(input)
        }
        let refresh: Issue?
        do {
            try await processing.reidentifyLocked(input, root: root, ownerName: ownerName)
            refresh = nil
        } catch { refresh = issue(error).issue }
        return EditResult(personId: id, sampleSaved: id != nil && embedding != nil && cached.voiceModel != nil,
                          embeddingStatus: status(cached, id: speakerId), refreshError: refresh)
    }

    private func selection(_ request: Request, recording: RecordingInput, speakerId: String) throws -> VoiceSelection {
        let createNew = request.createNew == true
        if request.op == "clear" {
            guard request.personId == nil, request.name == nil, !createNew else { throw VoiceBankError.invalid }
            return .none
        }
        let explicitPerson = try request.personId.map { personId in
            guard request.name == nil, !createNew else { throw VoiceBankError.invalid }
            return VoiceSelection.person(try required(personId))
        }
        if request.op == "assign" {
            if let explicitPerson { return explicitPerson }
            return .name(try required(request.name), createNew: createNew)
        }

        let published: Transcript
        do {
            published = try ProcessingJSON.read(Transcript.self, from: recording.directory.appendingPathComponent("transcript.json"))
        } catch { throw ProcessingIssue("not_processed", "Сначала опубликуйте расшифровку.") }
        guard published.schema == 1 else { throw ProcessingIssue("unsupported_schema", "Версия расшифровки не поддерживается.") }
        guard let hypothesis = published.speakers.first(where: { $0.id == speakerId }),
              hypothesis.source == .screen || hypothesis.source == .voiceBank else {
            throw ProcessingIssue("not_found", "Для этого говорящего нет гипотезы.")
        }
        if let explicitPerson { return explicitPerson }
        if let name = request.name { return .name(try required(name), createNew: createNew) }
        if let personId = hypothesis.personId {
            guard !createNew else { throw VoiceBankError.invalid }
            return .person(personId)
        }
        return .name(try required(hypothesis.name), createNew: createNew)
    }

    private func diarization(_ input: RecordingInput) throws -> DiarizationCheckpoint {
        let url = input.directory.appendingPathComponent(".processing/diarize.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ProcessingIssue("not_processed", "Сначала выполните диаризацию.")
        }
        return try DiarizationCheckpoint.read(from: url)
    }

    private func status(_ cached: DiarizationCheckpoint, id: String) -> String {
        if cached.model == nil { return "needs_diarization" }
        return cached.embeddings.contains { $0.speakerId == id } ? "ready" : "insufficient_speech"
    }

    private func recording(_ path: String?) throws -> RecordingInput {
        let path = try required(path)
        guard path.hasPrefix("/"), !path.contains("\0") else { throw VoiceBankError.invalid }
        return try RecordingInput(URL(fileURLWithPath: path, isDirectory: true))
    }

    private func required(_ value: String?) throws -> String {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw VoiceBankError.invalid }
        return value
    }

    private func success<T: Encodable>(_ result: T) throws -> (Int32, Data) {
        (0, try ProcessingJSON.encode(Response(ok: true, result: result, error: nil)))
    }

    private func issue(_ error: Error) -> (code: Int32, issue: Issue) {
        if let error = error as? VoiceBankError {
            switch error {
            case .invalid: return (64, Issue(code: "invalid_request", message: "Проверьте параметры команды."))
            case .notFound: return (66, Issue(code: "not_found", message: "Человек или говорящий не найден."))
            case .busy: return (75, Issue(code: "busy", message: "Банк голосов занят."))
            case .storage: return (1, Issue(code: "storage_error", message: "Не удалось открыть или изменить банк голосов."))
            case .unsupportedSchema: return (1, Issue(code: "unsupported_schema", message: "Версия банка голосов не поддерживается."))
            case .personExists(let candidates):
                return (64, Issue(code: "person_exists", message: "Есть люди с таким именем или псевдонимом.", candidates: candidates))
            }
        }
        if let lock = error as? RecordingProcessingLock.Failure {
            if case .busy = lock { return (75, Issue(code: "busy", message: "Запись уже обрабатывается.")) }
            return (1, Issue(code: "storage_error", message: "Не удалось заблокировать запись."))
        }
        if let e = error as? ProcessingIssue {
            switch e.code {
            case "invalid_recording", "not_processed", "not_found": return (66, Issue(code: e.code, message: e.message))
            case "unsupported_schema", "schema": return (1, Issue(code: "unsupported_schema", message: e.message))
            default: return (1, Issue(code: "processing_failed", message: e.message))
            }
        }
        return (1, Issue(code: "storage_error", message: "Не удалось прочитать или сохранить данные."))
    }
}
