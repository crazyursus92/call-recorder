import Darwin
import Foundation
import SQLite3

public struct VoiceBank {
    private let directory: URL
    public init(root: URL) { directory = root.resolvingSymlinksInPath().appendingPathComponent("voices", isDirectory: true) }

    public func snapshot(recordingId: String, model: VoiceModel?) throws -> VoiceSnapshot {
        try open(write: false) { db in
            try db.transaction(write: false) {
                let people = try Self.people(db)
                let redirects = try db.rows("SELECT old_id, person_id FROM redirects") {
                    (try $0.requiredText(0), try $0.requiredText(1))
                }
                let corrections = try db.rows("SELECT speaker_id, person_id, intervals FROM corrections WHERE recording_id=?",
                                              [.text(recordingId)]) { row in
                    VoiceCorrection(speakerId: try row.requiredText(0), personId: row.text(1),
                                    intervals: try Self.decode([VoiceInterval].self, row.blob(2)))
                }
                var vectors: [String: [[Float]]] = [:]
                if let model {
                    let samples = try db.rows("SELECT person_id, vector FROM samples WHERE engine=? AND model_id=? AND revision=?",
                                              model.comparisonKey.map(VoiceDB.Value.text)) { row in
                        (try row.requiredText(0), try Self.readVector(row.blob(1)))
                    }
                    for (id, vector) in samples { vectors[id, default: []].append(vector) }
                }
                return VoiceSnapshot(people: Dictionary(uniqueKeysWithValues: people.map { ($0.personId, $0) }),
                                     redirects: Dictionary(uniqueKeysWithValues: redirects), corrections: corrections, vectors: vectors)
            }
        } ?? .empty
    }

    public func list() throws -> [VoicePersonSummary] {
        try open(write: false) { db in
            try db.transaction(write: false) {
                let people = try Self.people(db)
                let counts = try db.rows("SELECT person_id, count(DISTINCT recording_id) FROM corrections WHERE person_id IS NOT NULL GROUP BY person_id") {
                    (try $0.requiredText(0), $0.integer(1))
                }
                let count = Dictionary(uniqueKeysWithValues: counts)
                let rows = try db.rows("""
                    SELECT person_id, recording_id, speaker_id, intervals, clean_seconds, source,
                           engine, engine_version, model_id, revision
                    FROM samples ORDER BY recording_id, speaker_id
                    """) { row in
                    guard let source = VoiceOrigin(rawValue: try row.requiredText(5)) else { throw VoiceBankError.storage }
                    let model = VoiceModel(engine: try row.requiredText(6), engineVersion: try row.requiredText(7),
                                           id: try row.requiredText(8), revision: try row.requiredText(9))
                    let sample = VoiceSample(recordingId: try row.requiredText(1), speakerId: try row.requiredText(2),
                        intervals: try Self.decode([VoiceInterval].self, row.blob(3)), cleanSeconds: row.real(4),
                        source: source, model: model)
                    return (try row.requiredText(0), sample)
                }
                let groups = Dictionary(grouping: rows, by: { $0.0 })
                return people.map { person in
                    VoicePersonSummary(personId: person.personId, name: person.name, aliases: person.aliases,
                        recordingCount: count[person.personId, default: 0], samples: groups[person.personId, default: []].map { $0.1 })
                }
            }
        } ?? []
    }

    public func assign(recordingId: String, speakerId: String, intervals: [VoiceInterval],
                       selection: VoiceSelection, embedding: VoiceEmbedding?, model: VoiceModel?, origin: VoiceOrigin,
                       prepare: () throws -> Void = {}) throws -> String? {
        guard Self.validIdentifier(recordingId), Self.validIdentifier(speakerId),
              intervals.allSatisfy(\.isValid) else { throw VoiceBankError.invalid }
        return try open(write: true) { db in
            try db.transaction(write: true) {
                let personId: String?
                var newName: String?
                switch selection {
                case .person(let id):
                    personId = try Self.canonical(id, db)
                case .name(let raw, let createNew):
                    let name = try Self.cleanName(raw)
                    if !createNew {
                        let key = Self.normalized(name)
                        let matches = try Self.people(db).filter {
                            Self.normalized($0.name) == key || $0.aliases.contains { Self.normalized($0) == key }
                        }.map { VoiceCandidate(personId: $0.personId, name: $0.name) }
                        if !matches.isEmpty { throw VoiceBankError.personExists(matches) }
                    }
                    newName = name
                    personId = UUID().uuidString.lowercased()
                case .none:
                    personId = nil
                }
                try prepare()
                if let newName, let personId {
                    try db.run("INSERT INTO people VALUES (?, ?, ?)", [.text(personId), .text(newName), .blob(try Self.encode([String]()))])
                }
                let key: [VoiceDB.Value] = [.text(recordingId), .text(speakerId)]
                try db.run("""
                    INSERT INTO corrections VALUES (?, ?, ?, ?)
                    ON CONFLICT(recording_id, speaker_id) DO UPDATE SET person_id=excluded.person_id, intervals=excluded.intervals
                    """, key + [personId.map(VoiceDB.Value.text) ?? .null, .blob(try Self.encode(intervals))])
                try db.run("DELETE FROM samples WHERE recording_id=? AND speaker_id=?", key)
                if let personId, let model, let embedding, embedding.speakerId == speakerId,
                   embedding.isUsable, let norm = VoiceEmbedding.unitVector(embedding.vector) {
                    try db.run("INSERT INTO samples VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", key + [
                        .text(personId), .blob(try Self.encode(embedding.intervals)), .real(embedding.cleanSeconds),
                        .text(origin.rawValue), .text(model.engine), .text(model.engineVersion), .text(model.id),
                        .text(model.revision), .blob(Self.vectorBytes(norm)),
                    ])
                }
                return personId
            }
        } ?? nil
    }

    public func rename(personId: String, name: String, aliases: [String]?) throws -> String {
        let name = try Self.cleanName(name)
        let aliases = try aliases.map(Self.cleanAliases)
        return try change { db in
            let id = try Self.canonical(personId, db)
            if let aliases {
                try db.run("UPDATE people SET name=?, aliases=? WHERE id=?", [.text(name), .blob(try Self.encode(aliases)), .text(id)])
            } else {
                try db.run("UPDATE people SET name=? WHERE id=?", [.text(name), .text(id)])
            }
            return id
        }
    }

    public func merge(sourceId: String, targetId: String) throws -> String {
        try change { db in
            let source = try Self.canonical(sourceId, db), target = try Self.canonical(targetId, db)
            guard source != target else { throw VoiceBankError.invalid }
            let people = try Self.people(db)
            guard let from = people.first(where: { $0.personId == source }),
                  let to = people.first(where: { $0.personId == target }) else { throw VoiceBankError.notFound }
            let names = Self.uniqueAliases(to.aliases + [from.name] + from.aliases, excluding: to.name)
            try db.run("UPDATE people SET aliases=? WHERE id=?", [.blob(try Self.encode(names)), .text(target)])
            for query in ["UPDATE samples SET person_id=? WHERE person_id=?",
                          "UPDATE corrections SET person_id=? WHERE person_id=?",
                          "UPDATE redirects SET person_id=? WHERE person_id=?"] {
                try db.run(query, [.text(target), .text(source)])
            }
            try db.run("DELETE FROM people WHERE id=?", [.text(source)])
            try db.run("INSERT INTO redirects VALUES (?, ?)", [.text(source), .text(target)])
            return target
        }
    }

    public func delete(personId: String) throws -> String {
        try change { db in
            let id = try Self.canonical(personId, db)
            try db.run("DELETE FROM people WHERE id=?", [.text(id)])
            return id
        }
    }

    private func change<T>(_ action: (VoiceDB) throws -> T) throws -> T {
        guard let result = try open(write: true, create: false, { db in
            try db.transaction(write: true) { try action(db) }
        }) else { throw VoiceBankError.notFound }
        return result
    }

    private func open<T>(write: Bool, create: Bool = true, _ action: (VoiceDB) throws -> T) throws -> T? {
        let manager = FileManager.default
        let url = directory.appendingPathComponent("voicebank.sqlite")
        let path = url.path
        if write, create {
            let root = directory.deletingLastPathComponent()
            do { try manager.createDirectory(at: root, withIntermediateDirectories: true) }
            catch {
                var existing = ObjCBool(false)
                guard manager.fileExists(atPath: root.path, isDirectory: &existing), existing.boolValue else { throw error }
            }
            if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw VoiceBankError.storage }
        } else if !manager.fileExists(atPath: path) {
            return nil
        }
        var dir = stat()
        guard lstat(directory.path, &dir) == 0, dir.st_mode & S_IFMT == S_IFDIR,
              dir.st_mode & 0o777 == 0o700 else { throw VoiceBankError.storage }
        // Сериализуем также открытие и инициализацию (SQLite сам сериализует SQL-транзакции).
        let lock = try acquireLock(write: write)
        defer { close(lock) }
        if write, create {
            let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if fd >= 0 { close(fd) }
            else if errno != EEXIST { throw VoiceBankError.storage }
        }
        var file = stat()
        guard lstat(path, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
              file.st_mode & 0o777 == 0o600 else { throw VoiceBankError.storage }
        // Foundation может оставить /var вместо /private/var; SQLite NOFOLLOW проверяет весь путь.
        guard let resolvedDirectory = realpath(directory.path, nil) else { throw VoiceBankError.storage }
        defer { free(resolvedDirectory) }
        let databasePath = String(cString: resolvedDirectory) + "/voicebank.sqlite"
        var handle: OpaquePointer?
        // Уже существующая база может потребовать отката уцелевшего rollback-журнала.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        let result = sqlite3_open_v2(databasePath, &handle, flags, nil)
        defer { sqlite3_close_v2(handle) }
        guard result == SQLITE_OK, let handle else {
            throw result == SQLITE_BUSY ? VoiceBankError.busy : VoiceBankError.storage
        }
        sqlite3_busy_timeout(handle, 3_000)
        let db = VoiceDB(handle: handle)
        if write {
            try db.exec("PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON; PRAGMA synchronous=FULL;")
            let mode = try db.rows("PRAGMA journal_mode=DELETE") { try $0.requiredText(0) }.first
            guard mode?.lowercased() == "delete" else { throw VoiceBankError.storage }
            try db.transaction(write: true) {
                let version = try db.rows("PRAGMA user_version") { $0.integer(0) }.first
                if version == 0, create, try Self.isUninitialized(db) {
                    try db.exec(Self.schema)
                } else if version != 1 { throw VoiceBankError.unsupportedSchema }
            }
            return try action(db)
        }
        let version = try db.rows("PRAGMA user_version") { $0.integer(0) }.first
        if version == 0, try Self.isUninitialized(db) { return nil }
        guard version == 1 else { throw VoiceBankError.unsupportedSchema }
        return try action(db)
    }

    private static func isUninitialized(_ db: VoiceDB) throws -> Bool {
        try db.rows("SELECT 1 FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' LIMIT 1") { $0.integer(0) }.isEmpty
    }

    private func acquireLock(write: Bool) throws -> Int32 {
        let path = directory.appendingPathComponent(".voicebank.lock").path
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw VoiceBankError.storage }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_mode & 0o777 == 0o600 else {
            close(fd)
            throw VoiceBankError.storage
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while flock(fd, (write ? LOCK_EX : LOCK_SH) | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR else {
                close(fd)
                throw VoiceBankError.storage
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                close(fd)
                throw VoiceBankError.busy
            }
            usleep(10_000)
        }
        return fd
    }

    private static let schema = """
        CREATE TABLE people(id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, aliases BLOB NOT NULL);
        CREATE TABLE redirects(old_id TEXT PRIMARY KEY NOT NULL, person_id TEXT NOT NULL REFERENCES people(id) ON DELETE CASCADE);
        CREATE TABLE corrections(
          recording_id TEXT NOT NULL, speaker_id TEXT NOT NULL, person_id TEXT REFERENCES people(id) ON DELETE SET NULL,
          intervals BLOB NOT NULL, PRIMARY KEY(recording_id, speaker_id)
        );
        CREATE TABLE samples(
          recording_id TEXT NOT NULL, speaker_id TEXT NOT NULL, person_id TEXT NOT NULL REFERENCES people(id) ON DELETE CASCADE,
          intervals BLOB NOT NULL, clean_seconds REAL NOT NULL, source TEXT NOT NULL, engine TEXT NOT NULL,
          engine_version TEXT NOT NULL, model_id TEXT NOT NULL, revision TEXT NOT NULL, vector BLOB NOT NULL,
          PRIMARY KEY(recording_id, speaker_id)
        );
        CREATE INDEX samples_model ON samples(engine, model_id, revision);
        CREATE INDEX samples_person ON samples(person_id);
        CREATE INDEX corrections_person ON corrections(person_id);
        PRAGMA user_version=1;
        """

    private static func people(_ db: VoiceDB) throws -> [VoicePerson] {
        try db.rows("SELECT id, name, aliases FROM people ORDER BY name, id") {
            VoicePerson(personId: try $0.requiredText(0), name: try $0.requiredText(1),
                        aliases: try decode([String].self, $0.blob(2)))
        }
    }

    private static func canonical(_ id: String, _ db: VoiceDB) throws -> String {
        guard validIdentifier(id) else { throw VoiceBankError.invalid }
        let rows = try db.rows("SELECT id FROM people WHERE id=? UNION ALL SELECT person_id FROM redirects WHERE old_id=?",
                               [.text(id), .text(id)]) { try $0.requiredText(0) }
        guard let result = rows.first else { throw VoiceBankError.notFound }
        return result
    }

    private static func validIdentifier(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 256 && !text.contains("\0")
    }

    private static func cleanName(_ text: String) throws -> String {
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty, clean.utf8.count <= 200, !clean.contains("\0") else { throw VoiceBankError.invalid }
        return clean
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    private static func cleanAliases(_ aliases: [String]) throws -> [String] {
        guard aliases.count <= 50 else { throw VoiceBankError.invalid }
        return uniqueAliases(try aliases.map(cleanName))
    }

    private static func uniqueAliases(_ aliases: [String], excluding: String = "") -> [String] {
        var seen = Set([normalized(excluding)])
        return aliases.filter { seen.insert(normalized($0)).inserted }
    }

    private static func vectorBytes(_ vector: [Float]) -> Data {
        let words = vector.map { $0.bitPattern.littleEndian }
        return words.withUnsafeBytes { Data($0) }
    }

    private static func readVector(_ bytes: Data) throws -> [Float] {
        guard bytes.count == 256 * MemoryLayout<UInt32>.size else { throw VoiceBankError.storage }
        let vector = bytes.withUnsafeBytes { input in
            (0..<256).map { Float(bitPattern: UInt32(littleEndian: input.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
        guard let norm = VoiceEmbedding.unitVector(vector) else { throw VoiceBankError.storage }
        return norm
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(value)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }
}
