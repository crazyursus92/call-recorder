import CryptoKit
import Foundation

/// Делегат получает порции данных на последовательной очереди URLSession.
final class UpdateTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int64
    private let exactSize: Bool
    private let file: FileHandle?
    private let progress: (Double) -> Void
    private var data = Data()
    private var digest = SHA256()
    private var received: Int64 = 0
    private var failure: Error?
    private var continuation: CheckedContinuation<ResultData, Error>?

    struct ResultData {
        let data: Data
        let sha256: String
    }

    private init(limit: Int64, file: FileHandle?, progress: @escaping (Double) -> Void) {
        self.limit = limit
        self.exactSize = file != nil
        self.file = file
        self.progress = progress
    }

    static func fetch(_ url: URL, using configuration: URLSessionConfiguration, limit: Int64,
                      file: FileHandle? = nil, progress: @escaping (Double) -> Void = { _ in }) async throws -> ResultData {
        guard UpdateConfig.accepts(url) else {
            throw UpdateError(code: "url", message: "Для обновлений нужен адрес HTTPS.")
        }
        let transfer = UpdateTransfer(limit: limit, file: file, progress: progress)
        if url.isFileURL {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            while true {
                try Task.checkCancellation()
                let remaining = limit - transfer.received
                let maximum = remaining < 65_536 ? Int(remaining) + 1 : 65_536
                guard let chunk = try input.read(upToCount: maximum), !chunk.isEmpty else { break }
                try transfer.append(chunk)
            }
            return try transfer.finish()
        }

        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            let result = try await withCheckedThrowingContinuation { continuation in
                transfer.continuation = continuation
                cancellation.start(session.dataTask(with: url))
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            cancellation.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme?.lowercased() == "https", UpdateConfig.accepts(url) else {
            failure = UpdateError(code: "redirect", message: "Сервер обновлений перенаправил запрос на недопустимый адрес.")
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard failure == nil, let response = response as? HTTPURLResponse, response.statusCode == 200,
              let url = response.url, url.scheme?.lowercased() == "https", UpdateConfig.accepts(url) else {
            failure = failure ?? UpdateError(code: "http", message: "Сервер обновлений не вернул запрошенный файл.")
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > limit {
            failure = Self.sizeError
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard failure == nil else { return }
        do { try append(chunk) }
        catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let failure {
            continuation.resume(throwing: failure)
        } else if let error {
            let issue: Error = (error as? URLError)?.code == .cancelled ? CancellationError()
                : UpdateError(code: "network", message: "Не удалось получить обновление. Проверьте подключение к сети.")
            continuation.resume(throwing: issue)
        } else {
            continuation.resume(with: Result { try finish() })
        }
    }

    private func append(_ chunk: Data) throws {
        guard Int64(chunk.count) <= limit - received else { throw Self.sizeError }
        received += Int64(chunk.count)
        if let file {
            try file.write(contentsOf: chunk)
            digest.update(data: chunk)
            progress(Double(received) / Double(limit))
        } else {
            data.append(chunk)
        }
    }

    private func finish() throws -> ResultData {
        guard !exactSize || received == limit else { throw Self.sizeError }
        return ResultData(data: data, sha256: digest.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false

        func start(_ task: URLSessionTask) {
            lock.lock()
            defer { lock.unlock() }
            self.task = task
            if cancelled { task.cancel() } else { task.resume() }
        }

        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            task?.cancel()
        }
    }

    private static let sizeError = UpdateError(code: "size", message: "Размер полученного файла не совпадает с описанием обновления.")
}
