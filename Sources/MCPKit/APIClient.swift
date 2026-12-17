import Foundation

/// Ошибки клиента API. Тексты по-русски, без токена и внутренних путей.
enum APIError: Error {
    case notRunning
    case timeout
    case http(status: Int, code: String?, message: String?)
    case badResponse
    case transport
    case io(String)

    var message: String {
        switch self {
        case .notRunning:
            return "Запустите CallRecorder и включите API в настройках"
        case .timeout:
            return "CallRecorder не отвечает (таймаут 15 с). Попробуйте ещё раз."
        case .http(let status, let code, let message):
            if let message, !message.isEmpty { return message }
            if let code { return "Ошибка API CallRecorder (HTTP \(status), \(code))." }
            return "Ошибка API CallRecorder (HTTP \(status))."
        case .badResponse:
            return "Некорректный ответ API CallRecorder."
        case .transport:
            return "Не удалось выполнить запрос к API CallRecorder."
        case .io(let text):
            return text
        }
    }
}

struct APIEndpoint {
    let port: Int
    let token: String
}

/// HTTP-клиент к API работающего приложения. Только 127.0.0.1, без прокси и переадресаций.
final class APIClient {
    static let timeout: TimeInterval = 15

    let root: URL
    let config: URLSessionConfiguration
    private let session: URLSession

    /// protocolClasses — подмена транспорта в тестах (URLProtocol).
    init(root: URL, protocolClasses: [AnyClass]? = nil) {
        self.root = root
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = Self.timeout
        cfg.timeoutIntervalForResource = Self.timeout
        cfg.connectionProxyDictionary = [:]
        cfg.httpMaximumConnectionsPerHost = 2
        cfg.urlCache = nil
        cfg.urlCredentialStorage = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        if let protocolClasses { cfg.protocolClasses = protocolClasses }
        self.config = cfg
        self.session = URLSession(configuration: cfg, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// endpoint.json и token читаются на каждый вызов: приложение могло перезапуститься.
    func endpoint() throws -> APIEndpoint {
        let api = root.appendingPathComponent("api", isDirectory: true)
        guard let data = try? Data(contentsOf: api.appendingPathComponent("endpoint.json")),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (obj["schema"] as? NSNumber)?.intValue == 1,
              let port = (obj["port"] as? NSNumber)?.intValue, (1...65535).contains(port),
              let pid = (obj["pid"] as? NSNumber)?.int32Value, pid > 0,
              Self.processAlive(pid)
        else { throw APIError.notRunning }
        guard let raw = try? String(contentsOf: api.appendingPathComponent("token"), encoding: .utf8) else {
            throw APIError.notRunning
        }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw APIError.notRunning }
        return APIEndpoint(port: port, token: token)
    }

    static func processAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM // процесс существует, но принадлежит другому пользователю
    }

    // MARK: - Запросы

    func getJSON(path: String, query: [URLQueryItem] = []) async throws -> [String: Any] {
        let e = try endpoint()
        let (data, http) = try await perform(request("GET", path: path, query: query, endpoint: e))
        guard (200..<300).contains(http.statusCode) else { throw Self.apiError(data: data, status: http.statusCode) }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw APIError.badResponse }
        return obj
    }

    /// Команды start/stop/split: busy и failed приходят с HTTP 409 и тем же телом.
    func postCommand(path: String) async throws -> [String: Any] {
        let e = try endpoint()
        let (data, http) = try await perform(request("POST", path: path, endpoint: e))
        if http.statusCode == 409,
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           obj["outcome"] is String {
            return obj
        }
        guard (200..<300).contains(http.statusCode) else { throw Self.apiError(data: data, status: http.statusCode) }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw APIError.badResponse }
        return obj
    }

    func getText(path: String, query: [URLQueryItem] = []) async throws -> String {
        let e = try endpoint()
        let (data, http) = try await perform(request("GET", path: path, query: query, endpoint: e))
        guard (200..<300).contains(http.statusCode) else { throw Self.apiError(data: data, status: http.statusCode) }
        guard let text = String(data: data, encoding: .utf8) else { throw APIError.badResponse }
        return text
    }

    /// Потоковая загрузка файла в открытый FileHandle (не в память).
    /// Возвращает HTTP-статус и тело ошибки для не-2xx ответов.
    func download(path: String, into handle: FileHandle) async throws -> (status: Int, errorBody: Data) {
        let e = try endpoint()
        let req = try request("GET", path: path, endpoint: e)
        // Большой записи может не хватить 15 с; без данных 15 с — по-прежнему ошибка.
        let long = config.copy() as! URLSessionConfiguration
        long.timeoutIntervalForResource = 600
        return try await FileDownloader(handle: handle).run(request: req, config: long)
    }

    // MARK: - Внутреннее

    private func request(_ method: String, path: String, query: [URLQueryItem] = [], endpoint e: APIEndpoint) throws -> URLRequest {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = e.port
        comps.path = path
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else { throw APIError.badResponse }
        var req = URLRequest(url: url, timeoutInterval: Self.timeout)
        req.httpMethod = method
        req.setValue("Bearer \(e.token)", forHTTPHeaderField: "Authorization")
        req.setValue("close", forHTTPHeaderField: "Connection")
        return req
    }

    private func perform(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: req) }
        catch { throw Self.map(error) }
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        return (data, http)
    }

    static func apiError(data: Data, status: Int) -> APIError {
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let err = obj["error"] as? [String: Any] {
            return .http(status: status, code: err["code"] as? String, message: err["message"] as? String)
        }
        return .http(status: status, code: nil, message: nil)
    }

    static func map(_ error: Error) -> APIError {
        if let api = error as? APIError { return api }
        if let url = error as? URLError {
            switch url.code {
            case .timedOut: return .timeout
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost,
                 .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                return .notRunning
            default: return .transport
            }
        }
        return .transport
    }
}

/// Блокирует переадресации для обычных запросов.
private final class NoRedirects: NSObject, URLSessionDataDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Одноразовый делегат потоковой загрузки: куски сразу пишутся в файл, тело ошибки копится ограниченно.
private final class FileDownloader: NSObject, URLSessionDataDelegate {
    private let handle: FileHandle
    private let lock = NSLock()
    private var status = 0
    private var errorBody = Data()
    private var writeError = false
    private var finished = false
    private var continuation: CheckedContinuation<(Int, Data), Error>?
    private var session: URLSession?

    init(handle: FileHandle) {
        self.handle = handle
        super.init()
    }

    func run(request: URLRequest, config: URLSessionConfiguration) async throws -> (Int, Data) {
        defer { session?.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { cont in
            lock.lock()
            continuation = cont
            let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            session = s
            lock.unlock()
            s.dataTask(with: request).resume()
        }
    }

    private func finish(_ result: Result<(Int, Data), Error>) {
        lock.lock()
        guard !finished, let cont = continuation else { lock.unlock(); return }
        finished = true
        continuation = nil
        lock.unlock()
        cont.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let ok = (200..<300).contains(status)
        lock.unlock()
        if ok {
            do { try handle.write(contentsOf: data) }
            catch {
                lock.lock()
                writeError = true
                lock.unlock()
                dataTask.cancel()
            }
        } else {
            lock.lock()
            if errorBody.count < 65_536 { errorBody.append(data.prefix(65_536 - errorBody.count)) }
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let status = self.status
        let body = errorBody
        let failedWrite = writeError
        lock.unlock()
        if failedWrite {
            finish(.failure(APIError.io("Не удалось записать временный файл.")))
            return
        }
        if let error {
            finish(.failure(APIClient.map(error)))
            return
        }
        finish(.success((status, body)))
    }
}
