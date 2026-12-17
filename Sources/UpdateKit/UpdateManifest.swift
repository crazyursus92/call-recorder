import CryptoKit
import Foundation

public struct UpdateError: LocalizedError {
    public let code: String
    public let message: String
    public var errorDescription: String? { message }

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public struct UpdateManifest: Codable {
    public let schema: Int
    public let bundleID: String
    public let version: String
    public let build: Int
    public let minOS: String
    public let archive: String
    public let size: Int64
    public let sha256: String
    public let publishedAt: String
    public let notes: String

    public init(schema: Int = 1, bundleID: String, version: String, build: Int, minOS: String,
                archive: String, size: Int64, sha256: String, publishedAt: String, notes: String) {
        self.schema = schema
        self.bundleID = bundleID
        self.version = version
        self.build = build
        self.minOS = minOS
        self.archive = archive
        self.size = size
        self.sha256 = sha256
        self.publishedAt = publishedAt
        self.notes = notes
    }

    var proof: Proof? = nil

    struct Proof: Codable {
        let data: Data
        let signature: Data
    }

    enum CodingKeys: String, CodingKey {
        case schema, version, build, archive, size, sha256, notes
        case bundleID = "bundle_id"
        case minOS = "min_os"
        case publishedAt = "published_at"
    }

    public static func verified(data: Data, signature: Data, keys: [Data]) throws -> UpdateManifest {
        let signatureText = String(data: signature, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let signatureText, let bytes = Data(base64Encoded: signatureText), bytes.count == 64,
              keys.contains(where: {
                  (try? Curve25519.Signing.PublicKey(rawRepresentation: $0))?.isValidSignature(bytes, for: data) == true
              }) else {
            throw UpdateError(code: "signature", message: "Подпись описания обновления не прошла проверку.")
        }
        var manifest: UpdateManifest
        do {
            manifest = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw UpdateError(code: "manifest", message: "Не удалось прочитать описание обновления.")
        }
        try manifest.validate()
        manifest.proof = Proof(data: data, signature: signature)
        return manifest
    }

    private func validate() throws {
        let validName = archive.utf8.count <= 255 && archive.range(
            of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\.zip\z"#, options: .regularExpression
        ) != nil
        guard validName else {
            throw UpdateError(code: "archive_name", message: "В описании указано недопустимое имя архива.")
        }
        guard schema == 1, !bundleID.isEmpty, !version.isEmpty, build > 0, size > 0,
              sha256.range(of: #"\A[0-9A-Fa-f]{64}\z"#, options: .regularExpression) != nil,
              Self.osParts(minOS) != nil, ISO8601DateFormatter().date(from: publishedAt) != nil
                  || Self.fractionalDate(publishedAt) else {
            throw UpdateError(code: "manifest", message: "В описании обновления есть недопустимые значения.")
        }
    }

    private static func fractionalDate(_ value: String) -> Bool {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) != nil
    }

    private static func osParts(_ value: String) -> [Int]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in
            part.utf8.allSatisfy { (48...57).contains($0) } ? Int(part) : nil
        }
        guard (1...3).contains(parts.count), numbers.count == parts.count else { return nil }
        return numbers + Array(repeating: 0, count: 3 - numbers.count)
    }

    var supportsCurrentOS: Bool {
        guard let minimum = Self.osParts(minOS) else { return false }
        let current = ProcessInfo.processInfo.operatingSystemVersion
        return ![current.majorVersion, current.minorVersion, current.patchVersion].lexicographicallyPrecedes(minimum)
    }
}

public struct UpdateConfig {
    public let feed: URL
    public let keys: [Data]
    public let bundleID: String
    public let build: Int
    public let version: String
    public let appURL: URL
    public let workDirectory: URL

    public init(feed: URL, keys: [Data], bundleID: String, build: Int, version: String, appURL: URL, workDirectory: URL) {
        self.feed = feed
        self.keys = keys
        self.bundleID = bundleID
        self.build = build
        self.version = version
        self.appURL = UpdatePaths.systemPath(appURL)
        self.workDirectory = UpdatePaths.systemPath(workDirectory)
    }

    public init?(bundle: Bundle, root: URL) {
        guard let address = bundle.object(forInfoDictionaryKey: "CRUpdateFeedURL") as? String,
              let feed = URL(string: address), Self.accepts(feed),
              let encoded = bundle.object(forInfoDictionaryKey: "CRUpdatePublicKeys") as? [String],
              let bundleID = bundle.bundleIdentifier,
              let buildString = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let build = Int(buildString), build > 0,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty, bundle.bundleURL.pathExtension == "app" else { return nil }
        let keys = encoded.compactMap { Data(base64Encoded: $0) }.filter { $0.count == 32 }
        guard !keys.isEmpty, keys.count == encoded.count else { return nil }
        self.init(feed: feed, keys: keys, bundleID: bundleID, build: build, version: version,
                  appURL: bundle.bundleURL, workDirectory: root.appendingPathComponent("updates", isDirectory: true))
    }

    static func accepts(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil, url.fragment == nil else { return false }
        if url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty { return true }
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if url.isFileURL, url.host.map({ $0.isEmpty || $0 == "localhost" }) ?? true {
            return environment["CALLRECORDER_HOME"]?.isEmpty == false
                || NSClassFromString("XCTestCase") != nil
        }
        #endif
        return false
    }

    var manifestURL: URL {
        feed.lastPathComponent == "latest.json" ? feed : feed.appendingPathComponent("latest.json")
    }
}

public struct PreparedUpdate {
    public let manifest: UpdateManifest
    public let newApp: URL
    public let currentApp: URL
    public let losesPermissions: Bool

    let attempt: UUID
    let lease: UpdateLock
}
