import CryptoKit
import Foundation
import Security

/// Шифрование резервной копии банка голосов: AES-GCM, ключ 256 бит.
/// Формат файла: «CRVB1» + nonce (12) + шифротекст + тег (16); «CRVB1» — ещё и связанные данные.
public enum BackupCrypto {
    static let magic = Data("CRVB1".utf8)
    /// Текст ключа для менеджера паролей: «crvb1-» и base64.
    static let keyPrefix = "crvb1-"

    public static func seal(_ plain: Data, key: SymmetricKey) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, authenticating: magic)
        guard let combined = box.combined else { throw CocoaError(.coderInvalidValue) }
        return magic + combined
    }

    public static func open(_ sealed: Data, key: SymmetricKey) throws -> Data {
        guard sealed.count > magic.count + 28, sealed.prefix(magic.count) == magic else {
            throw BackupKeyError.notABackup
        }
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: sealed.dropFirst(magic.count)), using: key, authenticating: magic)
        } catch { throw BackupKeyError.wrongKey }
    }

    public static func text(of key: SymmetricKey) -> String {
        keyPrefix + key.withUnsafeBytes { Data($0) }.base64EncodedString()
    }

    public static func key(fromText raw: String) throws -> SymmetricKey {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(keyPrefix), let data = Data(base64Encoded: String(text.dropFirst(keyPrefix.count))),
              data.count == 32 else { throw BackupKeyError.badKeyText }
        return SymmetricKey(data: data)
    }

    /// Короткий отпечаток ключа: по нему видно, что копию надо перезалить после смены ключа.
    static func fingerprint(_ key: SymmetricKey) -> String {
        let digest = SHA256.hash(data: key.withUnsafeBytes { Data($0) } + Data("fingerprint".utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

public enum BackupKeyError: Error, Equatable, LocalizedError {
    case notABackup, wrongKey, badKeyText, keychain(Int32)

    public var errorDescription: String? {
        switch self {
        case .notABackup: return "Это не резервная копия голосов CallRecorder."
        case .wrongKey: return "Ключ не подходит к этой копии (или файл повреждён)."
        case .badKeyText: return "Ключ не распознан: он начинается с «crvb1-»."
        case .keychain(let status): return "Связка ключей: ошибка \(status)."
        }
    }
}

/// Ключ резервной копии в связке ключей этого Mac (рядом с ключом S3).
public enum BackupKeyStore {
    public static var keychainService = "CallRecorder.Backup"
    private static let account = "voices-backup-key"

    public static func load() -> SymmetricKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }

    /// Ключ есть — вернуть его, нет — создать новый случайный.
    public static func loadOrCreate() throws -> SymmetricKey {
        if let key = load() { return key }
        let key = SymmetricKey(size: .bits256)
        try save(key)
        return key
    }

    /// Записать ключ (при восстановлении на новом Mac). Прежний ключ заменяется.
    public static func save(_ key: SymmetricKey) throws {
        let data = key.withUnsafeBytes { Data($0) }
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
            status = SecItemAdd(base.merging(update) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw BackupKeyError.keychain(status) }
    }

    public static func delete() {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
    }
}
