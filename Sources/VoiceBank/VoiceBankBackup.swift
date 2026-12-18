import Darwin
import Foundation
import SQLite3

public extension VoiceBank {
    /// Человек по имени: существующий с таким именем или псевдонимом, иначе новый (без образцов голоса).
    /// Новые псевдонимы добавляются к найденному. Возвращает ID и признак «создан».
    /// `matchAliases: false` — искать только по имени: новые псевдонимы не склеивают разных людей.
    func ensurePerson(name raw: String, aliases rawAliases: [String] = [],
                      matchAliases: Bool = true) throws -> (personId: String, created: Bool) {
        let name = try Self.cleanName(raw)
        let aliases = try Self.cleanAliases(rawAliases)
        guard let result = try open(write: true, { db in
            try db.transaction(write: true) { () -> (String, Bool) in
                let keys = Set(([name] + (matchAliases ? aliases : [])).map(Self.normalized))
                let people = try Self.people(db)
                if let found = people.first(where: { p in
                    keys.contains(Self.normalized(p.name)) || p.aliases.contains { keys.contains(Self.normalized($0)) }
                }) {
                    let merged = Self.uniqueAliases(found.aliases + [name] + aliases, excluding: found.name)
                    if merged != found.aliases {
                        try db.run("UPDATE people SET aliases=? WHERE id=?", [.blob(try Self.encode(merged)), .text(found.personId)])
                    }
                    return (found.personId, false)
                }
                let id = UUID().uuidString.lowercased()
                try db.run("INSERT INTO people VALUES (?, ?, ?)",
                           [.text(id), .text(name), .blob(try Self.encode(Self.uniqueAliases(aliases, excluding: name)))])
                return (id, true)
            }
        }) else { throw VoiceBankError.storage }
        return (personId: result.0, created: result.1)
    }

    /// ID человека по имени или псевдониму (без учёта регистра), nil — такого нет.
    func findPerson(name: String) throws -> String? {
        let key = Self.normalized(name)
        guard !key.isEmpty else { return nil }
        return try list().first { p in
            Self.normalized(p.name) == key || p.aliases.contains { Self.normalized($0) == key }
        }?.personId
    }

    /// Текущий ID человека с учётом слияний; nil — человека удалили.
    func resolve(personId: String) throws -> String? {
        try open(write: false) { db in
            try db.transaction(write: false) { try? Self.canonical(personId, db) }
        } ?? nil
    }

    /// Люди и записи, где им назначен говорящий (по ручным и подтверждённым решениям).
    func meetings() throws -> [String: [String]] {
        try open(write: false) { db in
            try db.transaction(write: false) {
                let rows = try db.rows("SELECT DISTINCT person_id, recording_id FROM corrections WHERE person_id IS NOT NULL ORDER BY recording_id") {
                    (try $0.requiredText(0), try $0.requiredText(1))
                }
                return Dictionary(grouping: rows, by: { $0.0 }).mapValues { $0.map(\.1) }
            }
        } ?? [:]
    }

    /// Файл базы: по его размеру и времени изменения видно, что банк менялся.
    var databaseURL: URL { directory.appendingPathComponent("voicebank.sqlite") }

    /// Согласованная копия базы (SQLite backup) во временный файл 0600. nil — банка ещё нет.
    func backupData() throws -> Data? {
        try open(write: false) { db in
            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent("voicebank-\(UUID().uuidString).sqlite")
            let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw VoiceBankError.storage }
            close(fd)
            defer { unlink(temporary.path) }
            var target: OpaquePointer?
            guard sqlite3_open_v2(temporary.path, &target, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let target else {
                sqlite3_close_v2(target)
                throw VoiceBankError.storage
            }
            defer { sqlite3_close_v2(target) }
            guard let backup = sqlite3_backup_init(target, "main", db.handle, "main") else { throw VoiceBankError.storage }
            let step = sqlite3_backup_step(backup, -1)
            guard sqlite3_backup_finish(backup) == SQLITE_OK, step == SQLITE_DONE else { throw VoiceBankError.storage }
            return try Data(contentsOf: temporary)
        }
    }

    /// Восстановление банка из копии. Существующий непустой банк заменяется только с `replace`;
    /// прежний файл остаётся рядом как `voicebank.sqlite.before-restore-<время>`.
    func restore(_ data: Data, replace: Bool) throws {
        let manager = FileManager.default
        let root = directory.deletingLastPathComponent()
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw VoiceBankError.storage }
        let candidate = directory.appendingPathComponent(".restore-\(UUID().uuidString).sqlite")
        let fd = Darwin.open(candidate.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw VoiceBankError.storage }
        close(fd)
        defer { unlink(candidate.path) }
        try data.write(to: candidate)
        guard Self.isValidBank(candidate) else { throw VoiceBankError.invalid }
        let existing = (try? list()) ?? []
        if !existing.isEmpty, !replace { throw VoiceBankError.personExists([]) }
        let lockPath = directory.appendingPathComponent(".voicebank.lock").path
        let lock = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw VoiceBankError.storage }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw VoiceBankError.busy }
        if manager.fileExists(atPath: databaseURL.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            let kept = directory.appendingPathComponent("voicebank.sqlite.before-restore-\(stamp)")
            guard Darwin.rename(databaseURL.path, kept.path) == 0 else { throw VoiceBankError.storage }
        }
        guard Darwin.rename(candidate.path, databaseURL.path) == 0 else { throw VoiceBankError.storage }
    }

    private static func isValidBank(_ url: URL) -> Bool {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle); return false
        }
        defer { sqlite3_close_v2(handle) }
        let db = VoiceDB(handle: handle)
        guard (try? db.rows("PRAGMA integrity_check") { try $0.requiredText(0) })?.first == "ok",
              (try? db.rows("PRAGMA user_version") { $0.integer(0) })?.first == 1 else { return false }
        return (try? db.rows("SELECT count(*) FROM people") { $0.integer(0) }) != nil
    }
}
