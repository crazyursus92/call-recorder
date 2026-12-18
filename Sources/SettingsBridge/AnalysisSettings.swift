import Foundation
import Security

/// Настройки разбора встреч, общие для окна настроек (основное приложение) и процессов окон (разбор).
/// Только перечисления и функции: SettingsBridge линкуется и туда, и туда, классов здесь нет.
public enum AnalysisSettings {
    /// Ключи UserDefaults.
    public static let enabledKey = "autoAnalysis"
    public static let serviceKey = "analysisService"
    public static let ollamaURLKey = "analysisOllamaURL"
    public static let ollamaModelKey = "analysisOllamaModel"
    public static let anthropicModelKey = "analysisAnthropicModel"
    public static let openAIModelKey = "analysisOpenAIModel"

    public static let defaultOllamaURL = "http://127.0.0.1:11434"
    public static let defaultAnthropicModel = "claude-sonnet-4-5"
    public static let defaultOpenAIModel = "gpt-4o-mini"

    /// Сервисы в порядке показа; первый — по умолчанию. Значения совпадают с AnalysisService.
    public static let services: [(id: String, title: String)] = [
        ("claude-code", "Claude Code (подписка)"),
        ("codex-cli", "Codex (подписка ChatGPT)"),
        ("ollama", "Локальная модель (Ollama)"),
        ("anthropic-api", "Anthropic API (ключ)"),
        ("openai-api", "OpenAI API (ключ)"),
    ]

    /// Ключ API в Связке ключей: имя записи для сервиса (`anthropic-api`, `openai-api`), иначе nil.
    public static func keyAccount(for service: String) -> String? {
        ["anthropic-api", "openai-api"].contains(service) ? service : nil
    }

    /// Адрес Ollama: только http(s) с хостом; пустое — адрес по умолчанию.
    public static func normalizedOllamaURL(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return defaultOllamaURL }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return text.hasSuffix("/") ? String(text.dropLast()) : text
    }
}

/// Ключи API разбора в Связке ключей этого Mac (generic password). Ключ не логируется и не уходит в UserDefaults.
public enum AnalysisKeyStore {
    /// Service боевого приложения; тесты подменяют, чтобы не трогать настоящие ключи.
    public static var keychainService = "CallRecorder.AnalysisAPI"

    public static func load(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    /// Пустой ключ удаляет запись.
    public static func save(_ key: String, account: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        guard !trimmed.isEmpty else {
            SecItemDelete(base as CFDictionary)
            return
        }
        let data = Data(trimmed.utf8)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(base as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add.merge(update) { _, new in new }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: "SettingsBridge.AnalysisKeyStore", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Не удалось сохранить ключ в Связке ключей (код \(status))."])
        }
    }
}
