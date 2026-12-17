import Foundation
import Security

/// Хранение кредов S3 в Keychain (generic password). Секреты не логируются.
public enum CredentialStore {
    /// Service боевого приложения. Тесты подменяют на свой, чтобы не трогать реальный элемент.
    public static var keychainService = "CallRecorder.S3"
    private static let account = "s3-credentials"

    public static func load() -> S3Credentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let key = obj["accessKeyId"], let secret = obj["secretAccessKey"] else { return nil }
        return S3Credentials(accessKeyId: key, secretAccessKey: secret)
    }

    public static func save(_ c: S3Credentials) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "accessKeyId": c.accessKeyId,
            "secretAccessKey": c.secretAccessKey,
        ])
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(base as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: "UploadKit.CredentialStore", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Keychain: не удалось сохранить креды (OSStatus \(status))"])
        }
    }

    public static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
