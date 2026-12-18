import Foundation
import ProcessKit

final class HuggingFaceModels: ModelRemote {
    private static let host = "huggingface.co"
    private static let treeLimit = 2 * 1024 * 1024
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForResource = 3600
        session = URLSession(configuration: config)
    }

    deinit { session.invalidateAndCancel() }

    func latestWhisper() async throws -> String {
        struct Info: Decodable { let sha: String }
        let url = endpoint("/api/models/" + ModelPackages.whisperRepo + "/revision/main",
                           query: [URLQueryItem(name: "expand", value: "sha")])
        let (data, _) = try await small(url, limit: ModelCatalogCheck.configLimit, storage: false)
        return try JSONDecoder().decode(Info.self, from: data).sha
    }

    func tree(repo: String, sha: String, directory: String, recursive: Bool) async throws -> [ModelTreeEntry] {
        let suffix = directory.isEmpty ? "" : "/" + directory
        let path = "/api/models/" + repo + "/tree/" + sha + suffix
        let parameters = [URLQueryItem(name: "recursive", value: recursive ? "true" : "false"),
                          URLQueryItem(name: "limit", value: "1000")]
        var remaining = Self.treeLimit
        var entries: [ModelTreeEntry] = []
        var cursor: String?
        var visited: Set<String> = []
        repeat {
            let query = parameters + (cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
            let (page, response) = try await small(endpoint(path, query: query), limit: remaining, storage: false)
            remaining -= page.count
            entries += try JSONDecoder().decode([ModelTreeEntry].self, from: page)
            cursor = try nextCursor(response)
            if let cursor, (visited.count >= 32 || !visited.insert(cursor).inserted) {
                throw ProcessingIssue("model_listing", "Сервер вернул слишком много страниц списка файлов.")
            }
        } while cursor != nil
        return entries
    }

    func config(_ file: ModelDownload) async throws -> Data {
        try await small(resolve(file), limit: ModelCatalogCheck.configLimit, storage: true).0
    }

    func download(_ file: ModelDownload, progress: @escaping (Int64) -> Void) async throws -> URL {
        let delegate = Transfer(storage: true, limit: file.size, progress: progress)
        let (url, response) = try await session.download(from: resolve(file), delegate: delegate)
        do {
            _ = try checked(response, storage: true)
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func endpoint(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.host
        components.path = path
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }

    private func resolve(_ file: ModelDownload) -> URL {
        let source = file.source
        return endpoint("/" + source.repo + "/resolve/" + source.sha + "/" + source.remotePath(file.path))
    }

    private func nextCursor(_ response: HTTPURLResponse) throws -> String? {
        guard let link = response.value(forHTTPHeaderField: "Link"),
              let next = link.split(separator: ",").first(where: { $0.contains("rel=\"next\"") }) else { return nil }
        guard let start = next.firstIndex(of: "<"), let end = next.firstIndex(of: ">"), start < end,
              let url = URL(string: String(next[next.index(after: start)..<end])), Self.allowed(url, storage: false),
              let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "cursor" })?.value, !cursor.isEmpty, cursor.utf8.count <= 4096 else {
            throw ProcessingIssue("model_listing", "Сервер вернул недопустимую ссылку на страницу списка файлов.")
        }
        // Передаём только курсор в адрес исходного списка.
        return cursor
    }

    private func small(_ url: URL, limit: Int, storage: Bool) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(from: url, delegate: Transfer(storage: storage))
        defer { bytes.task.cancel() }
        let http = try checked(response, storage: storage)
        guard http.expectedContentLength <= limit else { throw tooLarge() }
        var result = Data()
        for try await byte in bytes {
            guard result.count < limit else { throw tooLarge() }
            result.append(byte)
        }
        return (result, http)
    }

    private func tooLarge() -> ProcessingIssue {
        ProcessingIssue("model_response_size", "Сервер вернул слишком большой список файлов или config.json.")
    }

    private func checked(_ response: URLResponse, storage: Bool) throws -> HTTPURLResponse {
        guard let url = response.url, Self.allowed(url, storage: storage),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ProcessingIssue("model_http", "Сервер не вернул данные модели (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        return http
    }

    static func allowed(_ url: URL, storage: Bool) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        guard host != Self.host else { return true }
        // Файлы моделей Hugging Face отдаёт со своих CDN, их имена меняются (cdn-lfs*.hf.co, us.aws.cdn.hf.co и т. п.).
        // Пускаем любой поддомен hf.co, но только за файлами: каждый сверяется по размеру и контрольной сумме из списка.
        guard storage else { return false }
        return host == "cdn-lfs.huggingface.co" || (host.hasSuffix(".hf.co") && !host.hasPrefix("."))
    }

    private final class Transfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let storage: Bool
        private let limit: Int64
        private let progress: (Int64) -> Void
        private var last = Int64.zero

        init(storage: Bool, limit: Int64 = 0, progress: @escaping (Int64) -> Void = { _ in }) {
            self.storage = storage
            self.limit = limit
            self.progress = progress
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map { HuggingFaceModels.allowed($0, storage: storage) } == true ? request : nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {}

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
                downloadTask.cancel()
                return
            }
            guard totalBytesWritten - last >= 4 * 1024 * 1024 else { return }
            last = totalBytesWritten
            progress(totalBytesWritten)
        }
    }
}
