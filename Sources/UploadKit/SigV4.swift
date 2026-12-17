import CryptoKit
import Foundation

/// AWS Signature Version 4 на CryptoKit, без внешних зависимостей.
public enum SigV4 {
    public static let emptyPayloadHash = sha256Hex(Data())

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Подписывает запрос и возвращает полный набор заголовков (включая Authorization).
    /// `headers` — заголовки, которые должны попасть в подпись (без host/authorization — добавляются сами).
    public static func signedHeaders(method: String,
                                     url: URL,
                                     headers: [String: String],
                                     payloadHash: String,
                                     credentials: S3Credentials,
                                     region: String,
                                     service: String = "s3",
                                     date: Date) -> [String: String] {
        let amzDate = self.amzDate(date)
        let shortDate = String(amzDate.prefix(8))
        let scope = "\(shortDate)/\(region)/\(service)/aws4_request"

        var h: [String: String] = [:]
        for (k, v) in headers { h[k.lowercased()] = collapseWhitespace(v) }
        h["host"] = hostHeader(url)
        h["x-amz-date"] = amzDate
        h["x-amz-content-sha256"] = payloadHash

        let sortedNames = h.keys.sorted()
        let canonicalHeaders = sortedNames.map { "\($0):\(h[$0]!)\n" }.joined()
        let signedHeaderList = sortedNames.joined(separator: ";")

        let canonicalRequest = [
            method.uppercased(),
            canonicalURI(url),
            canonicalQuery(url),
            canonicalHeaders,
            signedHeaderList,
            payloadHash,
        ].joined(separator: "\n")

        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            scope,
            sha256Hex(Data(canonicalRequest.utf8)),
        ].joined(separator: "\n")

        let kDate = hmac(key: Data("AWS4\(credentials.secretAccessKey)".utf8), message: shortDate)
        let kRegion = hmac(key: kDate, message: region)
        let kService = hmac(key: kRegion, message: service)
        let kSigning = hmac(key: kService, message: "aws4_request")
        let signature = hmac(key: kSigning, message: stringToSign).map { String(format: "%02x", $0) }.joined()

        h["authorization"] = "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyId)/\(scope), " +
            "SignedHeaders=\(signedHeaderList), Signature=\(signature)"
        return h
    }

    // MARK: - Канонизация

    /// Путь: каждый сегмент кодируется по RFC 3986 (unreserved), слеши сохраняются, без двойного кодирования.
    static func canonicalURI(_ url: URL) -> String {
        let path = url.path
        if path.isEmpty { return "/" }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        let encoded = segments.map { uriEncode(String($0)) }
        let result = encoded.joined(separator: "/")
        return result.isEmpty ? "/" : result
    }

    static func canonicalQuery(_ url: URL) -> String {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems, !items.isEmpty else { return "" }
        var pairs: [(String, String)] = []
        for item in items {
            pairs.append((uriEncode(item.name), uriEncode(item.value ?? "")))
        }
        pairs.sort { a, b in
            if a.0 == b.0 { return a.1 < b.1 }
            return a.0 < b.0
        }
        var parts: [String] = []
        for p in pairs { parts.append(p.0 + "=" + p.1) }
        return parts.joined(separator: "&")
    }

    static func hostHeader(_ url: URL) -> String {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = comps?.host ?? url.host ?? ""
        if let port = comps?.port,
           !(comps?.scheme == "https" && port == 443),
           !(comps?.scheme == "http" && port == 80) {
            return "\(host):\(port)"
        }
        return host
    }

    /// Percent-encoding для AWS: только A-Za-z0-9-._~ из UTF-8 байт, %XX заглавными.
    /// Юникод-буквы НЕ считаются допустимыми (в отличие от CharacterSet.alphanumerics).
    static func uriEncode(_ s: String) -> String {
        var out = ""
        for byte in s.utf8 {
            let unreserved = (byte >= 0x41 && byte <= 0x5A)   // A-Z
                || (byte >= 0x61 && byte <= 0x7A)             // a-z
                || (byte >= 0x30 && byte <= 0x39)             // 0-9
                || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E  // - . _ ~
            if unreserved {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    static func collapseWhitespace(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        return trimmed.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    static func amzDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: date)
    }

    private static func hmac(key: Data, message: String) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key))
        return Data(code)
    }
}
