import Foundation

struct HTTPRequest: Sendable {
    let method: String
    let path: [String]
    let query: [String: String]
    let headers: [String: String]
}

enum HTTPError: Int, Error {
    case badRequest = 400, unauthorized = 401, forbidden = 403, notFound = 404, methodNotAllowed = 405
    case timeout = 408, conflict = 409, tooLarge = 413, rangeNotSatisfiable = 416, internalError = 500

    var description: (code: String, message: String) {
        switch self {
        case .badRequest: return ("bad_request", "Некорректный запрос")
        case .unauthorized: return ("unauthorized", "Требуется действительный токен")
        case .forbidden: return ("forbidden", "Запрос запрещён")
        case .notFound: return ("not_found", "Ресурс не найден")
        case .methodNotAllowed: return ("method_not_allowed", "Метод не поддерживается")
        case .timeout: return ("bad_request", "Истекло время чтения запроса")
        case .conflict: return ("conflict", "Запись ещё не завершена")
        case .tooLarge: return ("too_large", "Превышен допустимый размер запроса")
        case .rangeNotSatisfiable: return ("bad_request", "Диапазон недоступен")
        case .internalError: return ("internal", "Не удалось сформировать ответ")
        }
    }
}

struct HTTPParser {
    static let headerLimit = 16 * 1024
    static let bodyLimit = 64 * 1024
    private static let delimiter = Data([13, 10, 13, 10])

    private var buffer = Data()
    private var scanOffset = 0
    private var pending: HTTPRequest?
    private var remaining = 0
    private var complete = false
    private(set) var isHead = false

    mutating func receive(_ data: Data) throws -> HTTPRequest? {
        guard !complete else { return nil }
        if pending == nil {
            buffer.append(data)
            isHead = buffer.starts(with: "HEAD ".utf8)
            guard let end = buffer.range(of: Self.delimiter, in: scanOffset..<buffer.endIndex) else {
                guard buffer.count < Self.headerLimit else { throw HTTPError.tooLarge }
                scanOffset = max(0, buffer.count - 3)
                return nil
            }
            guard end.upperBound <= Self.headerLimit else { throw HTTPError.tooLarge }
            let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            pending = try Self.parse(lines)
            remaining = try Self.bodyLength(pending?.headers["content-length"])
            remaining -= buffer.count - end.upperBound
            buffer = Data()
        } else {
            remaining -= data.count
        }
        // Запрос обрабатывается один раз. Остаток соединения не интерпретируется как запрос.
        complete = remaining <= 0
        return complete ? pending : nil
    }

    private static func parse(_ lines: [String]) throws -> HTTPRequest {
        let start = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard start.count == 3, isToken(start[0]), start[2] == "HTTP/1.1",
              start[1].utf8.allSatisfy({ (33...126).contains($0) && $0 != 35 }),
              start[1].hasPrefix("/") else { throw HTTPError.badRequest }
        let target = start[1].dropFirst().split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = try target[0].split(separator: "/", omittingEmptySubsequences: false).map { raw in
            guard let part = String(raw).removingPercentEncoding, part != ".", part != "..",
                  !part.utf8.contains(where: { $0 < 32 || $0 == 127 || $0 == 47 || $0 == 92 })
            else { throw HTTPError.badRequest }
            return part
        }
        var query: [String: String] = [:]
        if target.count == 2 {
            for pair in target[1].split(separator: "&") {
                let fields = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let name = String(fields[0]).removingPercentEncoding,
                      let value = (fields.count == 2 ? String(fields[1]) : "").removingPercentEncoding,
                      query.updateValue(value, forKey: name) == nil else { throw HTTPError.badRequest }
            }
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), isToken(line[..<colon]) else { throw HTTPError.badRequest }
            let raw = line[line.index(after: colon)...]
            guard raw.utf8.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else { throw HTTPError.badRequest }
            let name = line[..<colon].lowercased()
            let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if headers[name] == nil {
                headers[name] = value
            } else {
                switch name {
                case "content-length", "host", "authorization": throw HTTPError.badRequest
                case "range": headers[name] = ","
                default: break
                }
            }
        }
        guard headers["transfer-encoding"] == nil, headers["expect"] == nil else { throw HTTPError.badRequest }
        return HTTPRequest(method: String(start[0]), path: path, query: query, headers: headers)
    }

    private static func isToken(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || "!#$%&'*+-.^_`|~".utf8.contains($0)
        }
    }

    private static func bodyLength(_ value: String?) throws -> Int {
        guard let value else { return 0 }
        guard isDecimal(value) else { throw HTTPError.badRequest }
        guard let count = Int(value), count <= bodyLimit else { throw HTTPError.tooLarge }
        return count
    }
}

func isDecimal<S: StringProtocol>(_ value: S) -> Bool {
    !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
}

struct HTTPResponse: Sendable {
    enum Body: Sendable {
        case data(Data)
        case file(LocalFile, offset: Int64, length: Int64)

        var length: Int64 {
            switch self {
            case .data(let data): return Int64(data.count)
            case .file(_, _, let length): return length
            }
        }
    }

    let status: Int
    let type: String
    var headers: [String: String] = [:]
    let body: Body

    static func json<T: Encodable>(_ value: T, status: Int = 200) throws -> Self {
        Self(status: status, type: "application/json; charset=utf-8", body: .data(try JSONEncoder().encode(value)))
    }

    static func error(_ error: HTTPError, headers: [String: String] = [:]) -> Self {
        let details = error.description
        var response = (try? json(["error": ["code": details.code, "message": details.message]], status: error.rawValue))
            ?? Self(status: 500, type: "application/json; charset=utf-8", body: .data(Data()))
        response.headers = headers
        return response
    }

    var head: Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 408: reason = "Request Timeout"
        case 409: reason = "Conflict"
        case 413: reason = "Content Too Large"
        case 416: reason = "Range Not Satisfiable"
        default: reason = "Internal Server Error"
        }
        let fields = headers.merging([
            "Connection": "close", "Content-Type": type, "Content-Length": String(body.length),
            "Cache-Control": "no-store"
        ]) { _, required in required }
        var lines = ["HTTP/1.1 \(status) \(reason)"]
        lines += fields.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)" }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }
}

enum HTTPRange {
    static func resolve(_ header: String, size: Int64) -> Range<Int64>? {
        guard size > 0, header.lowercased().hasPrefix("bytes=") else { return nil }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = number(parts[1]), suffix > 0 else { return nil }
            return (size - min(suffix, size))..<size
        }
        guard let start = number(parts[0]), start < size else { return nil }
        if parts[1].isEmpty { return start..<size }
        guard let end = number(parts[1]), end >= start else { return nil }
        return start..<(min(end, size - 1) + 1)
    }

    private static func number(_ value: Substring) -> Int64? {
        guard isDecimal(value) else { return nil }
        return Int64(value) ?? .max
    }
}
