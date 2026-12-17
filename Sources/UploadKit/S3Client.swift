import Foundation
import os

/// Ошибка S3/сети с классификацией для очереди.
public struct S3Error: Error, Equatable {
    public let statusCode: Int?
    public let code: String?
    public let message: String?
    public let underlying: String?
    public let timedOut: Bool

    public init(statusCode: Int?, code: String?, message: String?, underlying: String?, timedOut: Bool = false) {
        self.statusCode = statusCode
        self.code = code
        self.message = message
        self.underlying = underlying
        self.timedOut = timedOut
    }

    public var isNoSuchUpload: Bool { code == "NoSuchUpload" }

    /// Ошибки авторизации: повтор без смены кредов бессмыслен.
    public var isAuthFailure: Bool {
        if statusCode == 401 || statusCode == 403 { return true }
        let authCodes: Set<String> = ["AccessDenied", "InvalidAccessKeyId", "SignatureDoesNotMatch",
                                      "InvalidToken", "ExpiredToken", "AuthorizationHeaderMalformed",
                                      "InvalidSecurity", "MissingSecurityHeader"]
        return code.map(authCodes.contains) ?? false
    }

    /// Сетевые ошибки и временные ошибки сервера — повторяем с backoff.
    public var isRetryable: Bool {
        if statusCode == nil { return true }
        if statusCode == 408 || statusCode == 429 { return true }
        if let s = statusCode, s >= 500 { return true }
        let retryCodes: Set<String> = ["RequestTimeout", "RequestTimeTooSkewed", "SlowDown",
                                       "InternalError", "ServiceUnavailable", "MissingETag"]
        return code.map(retryCodes.contains) ?? false
    }

    /// Понятное сообщение по-русски для UI (без секретов).
    public var userMessage: String {
        if isAuthFailure {
            let detail = [code, message].compactMap { $0 }.joined(separator: ": ")
            let http = statusCode.map { "HTTP \($0)" } ?? ""
            return "Ошибка авторизации S3 \(http) \(detail). Проверьте ключ и права (нужен s3:PutObject на префикс)."
                .replacingOccurrences(of: "  ", with: " ")
        }
        if let underlying {
            return "Сеть недоступна: \(underlying)"
        }
        let detail = [code, message].compactMap { $0 }.joined(separator: ": ")
        let http = statusCode.map { "HTTP \($0)" } ?? ""
        return "Ошибка S3 \(http) \(detail)".replacingOccurrences(of: "  ", with: " ")
    }
}

/// Транспорт S3. Выделен в протокол, чтобы юнит-тесты очереди шли без сети.
protocol S3Transport: Sendable {
    func putObject(key: String, body: Data, contentType: String?,
                   config: S3Config, credentials: S3Credentials) async throws -> String
    func createMultipartUpload(key: String, contentType: String?,
                               config: S3Config, credentials: S3Credentials) async throws -> String
    func uploadPart(key: String, uploadId: String, partNumber: Int, body: Data,
                    config: S3Config, credentials: S3Credentials) async throws -> String
    func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart],
                                 config: S3Config, credentials: S3Credentials) async throws -> String
}

/// Клиент S3 поверх URLSession. Только настроенный эндпойнт; только write-операции.
final class URLSessionS3Client: S3Transport, @unchecked Sendable {
    /// Простой соединения (нет данных) — 60 с.
    static let requestTimeout: TimeInterval = 60
    /// Полный ресурс: 8 МиБ при 32 КБ/с ≈ 256 с, берём 600 с с запасом.
    static let baseResourceTimeout: TimeInterval = 600
    /// Потолок эскалации при повторных таймаутах одной операции.
    static let maxResourceTimeout: TimeInterval = 4800

    private let baseSession: URLSession
    private let baseConfig: URLSessionConfiguration
    private let lock = NSLock()
    private var timeoutFailures: [String: Int] = [:]
    private var extraSessions: [TimeInterval: URLSession] = [:]
    private let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "UploadKit")

    init(protocolClasses: [AnyClass]? = nil) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = Self.requestTimeout
        cfg.timeoutIntervalForResource = Self.baseResourceTimeout
        cfg.httpMaximumConnectionsPerHost = 2
        if let protocolClasses { cfg.protocolClasses = protocolClasses }
        baseConfig = cfg
        baseSession = URLSession(configuration: cfg)
    }

    func putObject(key: String, body: Data, contentType: String?,
                   config: S3Config, credentials: S3Credentials) async throws -> String {
        let url = try objectURL(key: key, config: config)
        let request = signedRequest(method: "PUT", url: url, body: body, contentType: contentType,
                                    config: config, credentials: credentials)
        let (_, http) = try await perform(request, body: body, opId: Self.opId(key: key, kind: "put"))
        return try nonEmptyETag(http, operation: "PutObject")
    }

    func createMultipartUpload(key: String, contentType: String?,
                               config: S3Config, credentials: S3Credentials) async throws -> String {
        let url = try objectURL(key: key, config: config, query: [URLQueryItem(name: "uploads", value: "")])
        let request = signedRequest(method: "POST", url: url, body: Data(), contentType: contentType,
                                    config: config, credentials: credentials)
        let (data, _) = try await perform(request, body: Data(), opId: Self.opId(key: key, kind: "create"))
        guard let uploadId = S3XML.firstText(named: "UploadId", in: data), !uploadId.isEmpty else {
            throw S3Error(statusCode: 200, code: "MalformedXML",
                          message: "CreateMultipartUpload: нет UploadId в ответе", underlying: nil)
        }
        return uploadId
    }

    func uploadPart(key: String, uploadId: String, partNumber: Int, body: Data,
                    config: S3Config, credentials: S3Credentials) async throws -> String {
        let url = try objectURL(key: key, config: config, query: [
            URLQueryItem(name: "partNumber", value: String(partNumber)),
            URLQueryItem(name: "uploadId", value: uploadId),
        ])
        let request = signedRequest(method: "PUT", url: url, body: body, contentType: nil,
                                    config: config, credentials: credentials)
        let (_, http) = try await perform(request, body: body,
                                          opId: Self.opId(key: key, kind: "part", part: partNumber))
        return try nonEmptyETag(http, operation: "UploadPart \(partNumber)")
    }

    func completeMultipartUpload(key: String, uploadId: String, parts: [UploadedPart],
                                 config: S3Config, credentials: S3Credentials) async throws -> String {
        let url = try objectURL(key: key, config: config, query: [URLQueryItem(name: "uploadId", value: uploadId)])
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        xml += "<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
        for part in parts.sorted(by: { $0.number < $1.number }) {
            xml += "<Part><PartNumber>\(part.number)</PartNumber><ETag>\(escapeXML(part.etag))</ETag></Part>"
        }
        xml += "</CompleteMultipartUpload>"
        let body = Data(xml.utf8)
        let request = signedRequest(method: "POST", url: url, body: body, contentType: "application/xml",
                                    config: config, credentials: credentials)
        let (data, http) = try await perform(request, body: body, opId: Self.opId(key: key, kind: "complete"))
        // S3-совместимые могут вернуть 200 с <Error> в теле — это не успех.
        if let err = S3XML.rootError(in: data) {
            throw S3Error(statusCode: 200, code: err.code ?? "InternalError",
                          message: err.message ?? "CompleteMultipartUpload вернул Error в теле", underlying: nil)
        }
        var tag = etag(http)
        if tag.isEmpty {
            // Некоторые совместимые кладут ETag только в тело.
            tag = S3XML.firstText(named: "ETag", in: data) ?? ""
        }
        guard !tag.isEmpty else {
            throw S3Error(statusCode: 200, code: "MissingETag",
                          message: "CompleteMultipartUpload: нет ETag ни в заголовке, ни в теле", underlying: nil)
        }
        return tag
    }

    // MARK: - Сборка запросов

    func objectURL(key: String, config: S3Config, query: [URLQueryItem]? = nil) throws -> URL {
        var comps = URLComponents()
        let ep = config.endpoint
        comps.scheme = ep.scheme ?? "https"
        let basePath = ep.path == "/" ? "" : ep.path
        let rawPath: String
        if config.pathStyle {
            comps.host = ep.host
            rawPath = basePath + "/" + config.bucket + "/" + key
        } else {
            comps.host = config.bucket + "." + (ep.host ?? "")
            rawPath = basePath + "/" + key
        }
        comps.port = ep.port
        // После кодирования путь гарантированно ASCII — percentEncodedPath не упадёт.
        comps.percentEncodedPath = rawPath
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { SigV4.uriEncode(String($0)) }
            .joined(separator: "/")
        comps.queryItems = query
        guard let url = comps.url else {
            throw UploadLocalError.invalidConfig("Неверный эндпойнт S3: \(ep.absoluteString)")
        }
        return url
    }

    private func signedRequest(method: String, url: URL, body: Data, contentType: String?,
                               config: S3Config, credentials: S3Credentials) -> URLRequest {
        var headers: [String: String] = [:]
        if let contentType { headers["content-type"] = contentType }
        let signed = SigV4.signedHeaders(method: method, url: url, headers: headers,
                                         payloadHash: SigV4.sha256Hex(body),
                                         credentials: credentials, region: config.region,
                                         date: Date())
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (k, v) in signed { request.setValue(v, forHTTPHeaderField: k) }
        return request
    }

    private func perform(_ request: URLRequest, body: Data, opId: String) async throws -> (Data, HTTPURLResponse) {
        let timeout = resourceTimeout(for: opId)
        let session = sessionFor(resourceTimeout: timeout)
        do {
            let data: Data
            let response: URLResponse
            if body.isEmpty {
                (data, response) = try await session.data(for: request)
            } else {
                (data, response) = try await session.upload(for: request, from: body)
            }
            guard let http = response as? HTTPURLResponse else {
                throw S3Error(statusCode: nil, code: nil, message: nil, underlying: "не HTTP-ответ")
            }
            guard (200..<300).contains(http.statusCode) else {
                let err = S3XML.firstText(named: "Code", in: data)
                let msg = S3XML.firstText(named: "Message", in: data)
                log.error("S3 \(request.httpMethod ?? "?") \(http.statusCode) \(err ?? "?", privacy: .public)")
                throw S3Error(statusCode: http.statusCode, code: err, message: msg, underlying: nil)
            }
            noteSuccess(opId)
            return (data, http)
        } catch let e as S3Error {
            throw e
        } catch {
            let timedOut = (error as? URLError)?.code == .timedOut
            if timedOut {
                // Следующая попытка этой же операции получит больший таймаут ресурса.
                noteTimeout(opId)
                log.error("S3 таймаут операции, следующий таймаут ресурса \(self.resourceTimeout(for: opId), privacy: .public) с")
            }
            throw S3Error(statusCode: nil, code: nil, message: nil,
                          underlying: error.localizedDescription, timedOut: timedOut)
        }
    }

    private func nonEmptyETag(_ http: HTTPURLResponse, operation: String) throws -> String {
        let tag = etag(http)
        guard !tag.isEmpty else {
            throw S3Error(statusCode: 200, code: "MissingETag",
                          message: "\(operation): пустой ETag в ответе", underlying: nil)
        }
        return tag
    }

    private func etag(_ http: HTTPURLResponse) -> String {
        http.value(forHTTPHeaderField: "ETag") ?? ""
    }

    private func escapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - Таймауты с эскалацией

    static func opId(key: String, kind: String, part: Int = 0) -> String {
        part > 0 ? "\(key)#\(kind)\(part)" : "\(key)#\(kind)"
    }

    /// Текущий таймаут ресурса для операции: 600 с, ×2 за каждый подряд таймаут, потолок 4800 с.
    func resourceTimeout(for opId: String) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        let n = min(timeoutFailures[opId] ?? 0, 3)
        return min(Self.baseResourceTimeout * pow(2.0, Double(n)), Self.maxResourceTimeout)
    }

    private func noteTimeout(_ opId: String) {
        lock.lock()
        timeoutFailures[opId, default: 0] += 1
        lock.unlock()
    }

    private func noteSuccess(_ opId: String) {
        lock.lock()
        timeoutFailures[opId] = nil
        lock.unlock()
    }

    private func sessionFor(resourceTimeout: TimeInterval) -> URLSession {
        if resourceTimeout == Self.baseResourceTimeout { return baseSession }
        lock.lock()
        defer { lock.unlock() }
        if let s = extraSessions[resourceTimeout] { return s }
        // Копия базовой конфигурации: сохраняет protocolClasses и прочие настройки.
        let cfg = baseConfig.copy() as! URLSessionConfiguration
        cfg.timeoutIntervalForRequest = Self.requestTimeout
        cfg.timeoutIntervalForResource = resourceTimeout
        let s = URLSession(configuration: cfg)
        extraSessions[resourceTimeout] = s
        return s
    }
}

/// Минимальный разбор XML-ответов S3 (XMLParser из Foundation).
enum S3XML {
    static func firstText(named name: String, in data: Data) -> String? {
        let collector = TextCollector(target: name)
        let parser = XMLParser(data: data)
        parser.delegate = collector
        parser.parse()
        return collector.text
    }

    /// Код/Message, только если корневой элемент — Error (ответ 200 с ошибкой в теле).
    static func rootError(in data: Data) -> (code: String?, message: String?)? {
        let collector = ErrorCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        parser.parse()
        guard collector.root == "Error" else { return nil }
        return (collector.code, collector.message)
    }

    private final class TextCollector: NSObject, XMLParserDelegate {
        let target: String
        var text: String?
        private var depth = 0
        private var buffer = ""

        init(target: String) { self.target = target }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            if elementName == target { depth += 1; buffer = "" }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if depth > 0 { buffer += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?) {
            if elementName == target, depth > 0 {
                depth -= 1
                if text == nil { text = buffer }
            }
        }
    }

    private final class ErrorCollector: NSObject, XMLParserDelegate {
        var root: String?
        var code: String?
        var message: String?
        private var current: String?
        private var buffer = ""

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            if root == nil { root = elementName }
            if elementName == "Code" || elementName == "Message" {
                current = elementName
                buffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if current != nil { buffer += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?) {
            if elementName == current {
                if elementName == "Code", code == nil { code = buffer }
                if elementName == "Message", message == nil { message = buffer }
                current = nil
            }
        }
    }
}
