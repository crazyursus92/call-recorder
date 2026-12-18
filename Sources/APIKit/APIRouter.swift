import Foundation
import MeetingSearch

struct APIRouter: Sendable {
    let port: UInt16
    let token: String
    let control: RecorderControl

    func response(to request: HTTPRequest) async -> HTTPResponse {
        do { return try await route(request) }
        catch let error as HTTPError { return .error(error) }
        catch { return .error(.internalError) }
    }

    private func route(_ request: HTTPRequest) async throws -> HTTPResponse {
        let host = request.headers["host"]?.lowercased()
        guard host == "127.0.0.1:\(port)" || host == "localhost:\(port)",
              request.headers["origin"] == nil else { throw HTTPError.forbidden }
        if request.method == "GET", request.path == ["v1", "health"] {
            return try .json(["ok": true])
        }
        guard authorized(request.headers["authorization"]) else {
            return .error(.unauthorized, headers: ["WWW-Authenticate": "Bearer"])
        }
        try Task.checkCancellation()

        switch request.path {
        case ["v1", "health"]:
            return methodNotAllowed("GET")
        case ["v1", "status"]:
            guard request.method == "GET" else { return methodNotAllowed("GET") }
            return try .json(Status(value: await control.status()))
        case ["v1", "recordings"]:
            guard request.method == "GET" else { return methodNotAllowed("GET") }
            let rawLimit = request.query["limit"] ?? "20"
            let before = request.query["before"]
            guard isDecimal(rawLimit), let limit = Int(rawLimit), (1...100).contains(limit),
                  before.map(RecordingCatalog.validID) ?? true else { throw HTTPError.badRequest }
            return try await .json(catalog().page(limit: limit, before: before, query: request.query["query"]))
        case ["v1", "search"]:
            guard request.method == "GET" else { return methodNotAllowed("GET") }
            let text = (request.query["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawLimit = request.query["limit"] ?? "10"
            let since = request.query["since"].map(RecordingCatalog.day)
            let until = request.query["until"].map(RecordingCatalog.day)
            guard !text.isEmpty, text.count <= 200, isDecimal(rawLimit), let limit = Int(rawLimit), (1...50).contains(limit),
                  since != .some(nil), until != .some(nil) else { throw HTTPError.badRequest }
            return try await .json(catalog().search(query: text, since: since ?? nil, until: until ?? nil, limit: limit))
        default:
            break
        }

        let path = request.path
        guard path.first == "v1", path.count >= 3 else { throw HTTPError.notFound }
        if path[1] == "recording", path.count == 3, let command = APICommand(rawValue: path[2]) {
            guard request.method == "POST" else { return methodNotAllowed("POST") }
            let result = await control.perform(command)
            let status = result.outcome == .failed || result.outcome == .busy ? 409 : 200
            return try .json(Command(result: result), status: status)
        }
        guard path[1] == "recordings" else { throw HTTPError.notFound }
        let id = path[2]
        guard RecordingCatalog.validID(id) else { throw HTTPError.badRequest }
        if path.count == 3 {
            guard request.method == "GET" else { return methodNotAllowed("GET") }
            guard let recording = await catalog().recording(id) else { throw HTTPError.notFound }
            return try .json(recording)
        }

        let name: String
        switch path.count {
        case 4 where path[3] == "analysis":
            guard request.method == "GET" else { return methodNotAllowed("GET") }
            return try await .json(AnalysisPage(results: catalog().analysis(id)))
        case 4 where path[3] == "transcript":
            guard request.method == "GET" else { return methodNotAllowed("GET") }
            let format = request.query["format"] ?? "json"
            guard format == "json" || format == "md" else { throw HTTPError.badRequest }
            name = "transcript.\(format)"
        case 5 where path[3] == "files":
            guard RecordingCatalog.files.contains(path[4]) else { throw HTTPError.notFound }
            guard request.method == "GET" || request.method == "HEAD" else { return methodNotAllowed("GET, HEAD") }
            name = path[4]
        default:
            throw HTTPError.notFound
        }
        let file = try await catalog().file(name, id: id)
        return fileResponse(file, name: name, range: path[3] == "files" ? request.headers["range"] : nil)
    }

    private func catalog() async -> RecordingCatalog {
        let folders = await control.recordingFolders()
        let current = await control.status().recording?.id
        return RecordingCatalog(folders: folders, current: current)
    }

    private func authorized(_ header: String?) -> Bool {
        guard let header, let space = header.firstIndex(of: " "), header[..<space].lowercased() == "bearer",
              !token.isEmpty else { return false }
        let supplied = Array(header[header.index(after: space)...].utf8)
        let expected = Array(token.utf8)
        var difference = supplied.count ^ expected.count
        for (index, byte) in expected.enumerated() {
            difference |= Int(byte ^ (index < supplied.count ? supplied[index] : 0))
        }
        return difference == 0
    }

    private func methodNotAllowed(_ allow: String) -> HTTPResponse {
        .error(.methodNotAllowed, headers: ["Allow": allow])
    }

    private func fileResponse(_ file: LocalFile, name: String, range: String?) -> HTTPResponse {
        let type: String
        switch name {
        case "mic.m4a", "system.m4a": type = "audio/mp4"
        case "transcript.md": type = "text/markdown; charset=utf-8"
        default: type = "application/json; charset=utf-8"
        }
        var headers = ["Accept-Ranges": "bytes"]
        if let range {
            guard let bytes = HTTPRange.resolve(range, size: file.size) else {
                headers["Content-Range"] = "bytes */\(file.size)"
                return .error(.rangeNotSatisfiable, headers: headers)
            }
            headers["Content-Range"] = "bytes \(bytes.lowerBound)-\(bytes.upperBound - 1)/\(file.size)"
            return HTTPResponse(status: 206, type: type, headers: headers,
                                body: .file(file, offset: bytes.lowerBound, length: bytes.upperBound - bytes.lowerBound))
        }
        return HTTPResponse(status: 200, type: type, headers: headers, body: .file(file, offset: 0, length: file.size))
    }

    // В JSON статуса отсутствующие значения должны быть null.
    private struct Status: Encodable {
        let value: APIStatus

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: APIStatus.CodingKeys.self)
            try fields.encode(value.state, forKey: .state)
            try fields.encode(value.autoRecord, forKey: .autoRecord)
            try fields.encode(value.recording.map(Current.init), forKey: .recording)
            try fields.encode(value.lastRecordingID, forKey: .lastRecordingID)
            try fields.encode(value.error, forKey: .error)
            try fields.encode(value.appVersion, forKey: .appVersion)
        }

        private struct Current: Encodable {
            let value: APIStatus.Current

            func encode(to encoder: Encoder) throws {
                var fields = encoder.container(keyedBy: APIStatus.Current.CodingKeys.self)
                try fields.encode(value.id, forKey: .id)
                let dates = RecordingDates()
                let start = dates.date(value.startedAt).map(dates.utc) ?? value.startedAt
                try fields.encode(start, forKey: .startedAt)
                try fields.encode(value.manual, forKey: .manual)
                try fields.encode(value.sourceName, forKey: .sourceName)
                try fields.encode(value.title, forKey: .title)
            }
        }
    }

    private struct Command: Encodable {
        let outcome: APICommandResult.Outcome
        let changed: Bool
        let status: Status

        init(result: APICommandResult) {
            outcome = result.outcome
            changed = result.changed
            status = Status(value: result.status)
        }
    }
}

/// Итоги разбора встречи: шаблон (`summary`, `decisions`, …), текст и время.
struct AnalysisPage: Encodable {
    let results: [AnalysisTexts.Result]
}
