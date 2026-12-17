import Foundation

/// Установленный комплект модели на диске.
public struct InstalledModel: Equatable, Sendable {
    public let ref: ModelRef
    public let revision: String
    public let sizeBytes: Int64
    public let installedAt: Date?
    public let isActive: Bool
    public init(ref: ModelRef, revision: String, sizeBytes: Int64, installedAt: Date?, isActive: Bool) {
        self.ref = ref; self.revision = revision; self.sizeBytes = sizeBytes; self.installedAt = installedAt; self.isActive = isActive
    }
}

/// Что можно скачать. `revision == nil` — встроенная версия программы.
public struct AvailableModel: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable { case builtin, update, new }
    public let ref: ModelRef
    public let revision: String?
    public let sizeBytes: Int64?
    public let kind: Kind
    public init(ref: ModelRef, revision: String?, sizeBytes: Int64?, kind: Kind) {
        self.ref = ref; self.revision = revision; self.sizeBytes = sizeBytes; self.kind = kind
    }
}

/// Состояние раздела «Модели»: всё, что нужно окну, без UI и без сети.
public struct ModelsState: Equatable, Sendable {
    public var installed: [InstalledModel]
    public var available: [AvailableModel]
    public var selectedASR: ModelRef
    public var missing: [ModelRef]
    public var checkedAt: Date?
    public var unsupportedCount: Int
    public init(installed: [InstalledModel] = [], available: [AvailableModel] = [], selectedASR: ModelRef = ModelRef("large-v3-turbo"),
                missing: [ModelRef] = [], checkedAt: Date? = nil, unsupportedCount: Int = 0) {
        self.installed = installed; self.available = available; self.selectedASR = selectedASR
        self.missing = missing; self.checkedAt = checkedAt; self.unsupportedCount = unsupportedCount
    }

    /// Общий размер недостающих комплектов для баннера; пусто, если всё установлено.
    public var missingSizeText: String {
        guard !missing.isEmpty else { return "" }
        // Неизвестный размер оцениваем как «несколько ГБ» (2 ГБ).
        return Formatting.modelSize(megabytes: missing.reduce(0) { $0 + ($1.megabytes ?? 2048) })
    }
}

public enum ModelCatalogError: LocalizedError {
    case invalidModel
    public var errorDescription: String? { "Недопустимая модель для расшифровки." }
}

/// Чтение состояния моделей с диска и выбор модели для новых расшифровок.
/// Все файлы недоверенные: битый JSON, чужая схема, ссылки, огромные файлы и странные id просто пропускаются.
public enum ModelCatalog {
    /// Проверенные версии из программы; должны совпадать с ProcessKit (ModelPackages).
    static let whisperRevision = "0f63a7800b00dd0226abd051b906c246e1907482-06f233fe06e710322aca913c1bc4249a0d71fce1"
    static let fluidRevision = "df2625ac79a7ac6b65ad868fee6d80f320da4232"
    static let builtinIDs = ["large-v3-turbo", "large-v3", "community-1"]
    private static let knownFolders = ["openai_whisper-large-v3-v20240930_626MB", "openai_whisper-large-v3_947MB"]

    /// Короткая версия для списка: первые 7 знаков.
    public static func shortRevision(_ revision: String) -> String { String(revision.prefix(7)) }

    public static func load(root: URL = ModelStore.dataRoot) -> ModelsState {
        var state = ModelsState()
        let models = root.appendingPathComponent("models", isDirectory: true)

        // Выбор модели для новых расшифровок; битый или чужой файл — основная модель.
        if let settings = read(Settings.self, from: models.appendingPathComponent("settings.json")),
           settings.schema == 1, let id = settings.asrModel, ModelRef.isValidID(id), ModelRef(id).engine == "whisperkit" {
            state.selectedASR = ModelRef(id)
        }

        var installed: [InstalledModel] = []
        for engine in ["whisperkit", "fluidaudio"] {
            let engineDir = models.appendingPathComponent(engine, isDirectory: true)
            for id in children(engineDir).map(\.name) where ModelRef(id).engine == engine {
                let idDir = engineDir.appendingPathComponent(id, isDirectory: true)
                var kits: [(revision: String, date: Date, size: Int64, installedAt: Date?, matches: Bool)] = []
                for child in children(idDir) {
                    let inventoryURL = idDir.appendingPathComponent(child.name + "/inventory.json")
                    guard isRegularFile(inventoryURL) else { continue }
                    let inventory = read(Inventory.self, from: inventoryURL)
                    // Каждый файл не больше 1 ТиБ: чужие огромные числа не переполняют сумму.
                    let size = (inventory?.files ?? [:]).values.reduce(Int64(0)) { $0 + min(max($1, 0), 1 << 40) }
                    let date = (try? inventoryURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    kits.append((child.name, child.date, size, date, inventory?.revision == child.name))
                }
                let active = activeRevision(ModelRef(id), idDir: idDir, kits: kits)
                for kit in kits {
                    installed.append(InstalledModel(ref: ModelRef(id), revision: kit.revision, sizeBytes: kit.size,
                                                    installedAt: kit.installedAt, isActive: kit.revision == active && kit.matches))
                }
            }
        }
        state.installed = installed.sorted { ($0.ref.title, $0.revision) < ($1.ref.title, $1.revision) }

        // Встроенные модели показываем, только если их проверенной версии ещё нет на диске.
        var available: [AvailableModel] = []
        for id in builtinIDs {
            let bundled = bundledRevision(id) ?? ""
            if state.installed.contains(where: { $0.ref.id == id && $0.revision == bundled }) { continue }
            let ref = ModelRef(id)
            available.append(AvailableModel(ref: ref, revision: nil, sizeBytes: ref.megabytes.map { Int64($0) * 1024 * 1024 }, kind: .builtin))
        }
        if let catalog = read(Catalog.self, from: models.appendingPathComponent("catalog.json"), limit: 1 << 20), catalog.schema == 1 {
            state.checkedAt = LibraryDates.parse(catalog.checkedAt, using: ISO8601DateFormatter())
            state.unsupportedCount = max(0, catalog.unsupportedCount ?? 0)
            var seen = Set<String>()
            for entry in catalog.models ?? [] {
                guard let id = entry.id, ModelRef.isValidID(id),
                      let kind = entry.kind.flatMap(AvailableModel.Kind.init(rawValue:)), kind != .builtin,
                      let revision = entry.revision, isValidRevision(ModelRef(id), revision),
                      seen.insert(id + "/" + revision).inserted else { continue }
                available.append(AvailableModel(ref: ModelRef(id), revision: revision,
                                                sizeBytes: entry.sizeBytes.flatMap { $0 >= 0 ? $0 : nil }, kind: kind))
            }
        }
        state.available = available

        state.missing = [state.selectedASR, ModelRef("community-1")].filter { !ModelStore.isInstalled($0, root: root) }
        return state
    }

    /// Выбор модели для новых расшифровок: пишет settings.json (этот файл принадлежит окну).
    public static func select(_ ref: ModelRef, root: URL = ModelStore.dataRoot) throws {
        guard ModelRef.isValidID(ref.id), ref.engine == "whisperkit" else { throw ModelCatalogError.invalidModel }
        let dir = root.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("settings.json")
        // Незнакомые поля (например, будущий выбор по языкам) сохраняем.
        var settings: [String: Any] = [:]
        if let old = read(Settings.self, from: url), old.schema == 1, let data = try? Data(contentsOf: url),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { settings = object }
        settings["schema"] = 1
        settings["asr_model"] = ref.id
        try JSONSerialization.data(withJSONObject: settings).write(to: url, options: .atomic)
    }

    /// Какая версия используется: active.json, иначе встроенная, иначе самая свежая другая (только Whisper).
    /// Правила как у процесса обработки (ProcessKit.ModelDisk), но проверка дешёвая — по наличию комплекта.
    private static func activeRevision(_ ref: ModelRef, idDir: URL,
                                       kits: [(revision: String, date: Date, size: Int64, installedAt: Date?, matches: Bool)]) -> String? {
        let whole = kits.filter(\.matches)
        if let pointer = read(Active.self, from: idDir.appendingPathComponent("active.json")),
           pointer.schema == 1, let revision = pointer.revision, isValidRevision(ref, revision),
           whole.contains(where: { $0.revision == revision }) { return revision }
        if let bundled = bundledRevision(ref.id), whole.contains(where: { $0.revision == bundled }) { return bundled }
        guard ref.engine == "whisperkit" else { return nil }
        let bundled = bundledRevision(ref.id)
        return whole.filter { $0.revision != bundled }.sorted { ($0.date, $0.revision) > ($1.date, $1.revision) }.first?.revision
    }

    private static func bundledRevision(_ id: String) -> String? {
        switch id {
        case "large-v3-turbo", "large-v3": return whisperRevision
        case "community-1": return fluidRevision
        default: return nil
        }
    }

    /// Версия имеет смысл для этой модели: как ModelPackages.version в процессе обработки.
    private static func isValidRevision(_ ref: ModelRef, _ revision: String) -> Bool {
        if ref.engine == "fluidaudio" { return revision == fluidRevision }
        let parts = revision.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ isSHA(String($0)) }) else { return false }
        if bundledRevision(ref.id) != nil { return true }
        let id = ref.id
        return id.hasPrefix("openai_whisper-") && id.count > "openai_whisper-".count
            && !id.lowercased().contains(".en") && !knownFolders.contains(id)
    }

    private static func isSHA(_ s: String) -> Bool {
        s.utf8.count == 40 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Подкаталоги без скрытых файлов, ссылок и недопустимых имён; с датой изменения для порядка версий.
    private static func children(_ dir: URL) -> [(name: String, date: Date)] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys),
                                                                 options: [.skipsHiddenFiles])) ?? []
        return urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: keys), v.isDirectory == true, v.isSymbolicLink != true,
                  ModelRef.isValidID(url.lastPathComponent) else { return nil }
            return (url.lastPathComponent, v.contentModificationDate ?? .distantPast)
        }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return v.isRegularFile == true && v.isSymbolicLink != true
    }

    /// Маленький JSON с диска: ссылки, не-файлы и огромные файлы не читаются.
    private static func read<T: Decodable>(_ type: T.Type, from url: URL, limit: Int = 64 * 1024) -> T? {
        guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize, size <= limit else { return nil }
        return RawJSON.decode(type, from: url)
    }

    private struct Settings: Decodable { var schema: Int?; var asrModel: String? }
    private struct Active: Decodable { var schema: Int?; var revision: String? }
    private struct Inventory: Decodable { var revision: String?; var files: [String: Int64]? }
    private struct Catalog: Decodable {
        struct Entry: Decodable { var id: String?; var revision: String?; var sizeBytes: Int64?; var kind: String? }
        var schema: Int?; var checkedAt: String?; var unsupportedCount: Int?; var models: [Entry]?
    }
}