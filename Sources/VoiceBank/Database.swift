import Foundation
import SQLite3

struct VoiceDB {
    let handle: OpaquePointer

    func run(_ sql: String, _ values: [Value] = []) throws {
        try statement(sql, values) { statement in
            try check(sqlite3_step(statement), is: SQLITE_DONE)
        }
    }

    func rows<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) throws -> T) throws -> [T] {
        try statement(sql, values) { statement in
            var rows: [T] = []
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                rows.append(try read(Row(statement: statement)))
                status = sqlite3_step(statement)
            }
            try check(status, is: SQLITE_DONE)
            return rows
        }
    }

    func transaction<T>(write: Bool, _ action: () throws -> T) throws -> T {
        try run(write ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let result = try action()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func exec(_ sql: String) throws { try check(sqlite3_exec(handle, sql, nil, nil, nil), is: SQLITE_OK) }

    private func statement<T>(_ sql: String, _ values: [Value], _ action: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &prepared, nil), is: SQLITE_OK)
        guard let prepared else { throw VoiceBankError.storage }
        defer { sqlite3_finalize(prepared) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let result: Int32
            switch value {
            case .text(let string): result = sqlite3_bind_text(prepared, position, string, -1, copy)
            case .blob(let data):
                result = data.withUnsafeBytes { sqlite3_bind_blob(prepared, position, $0.baseAddress, Int32($0.count), copy) }
            case .real(let number): result = sqlite3_bind_double(prepared, position, number)
            case .null: result = sqlite3_bind_null(prepared, position)
            }
            try check(result, is: SQLITE_OK)
        }
        return try action(prepared)
    }

    private func check(_ actual: Int32, is expected: Int32) throws {
        guard actual != expected else { return }
        if actual & 0xFF == SQLITE_BUSY || actual & 0xFF == SQLITE_LOCKED { throw VoiceBankError.busy }
        throw VoiceBankError.storage
    }

    enum Value {
        case text(String), blob(Data), real(Double), null
    }

    struct Row {
        let statement: OpaquePointer
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        func requiredText(_ index: Int32) throws -> String {
            guard let value = text(index) else { throw VoiceBankError.storage }
            return value
        }
        func integer(_ index: Int32) -> Int { Int(sqlite3_column_int(statement, index)) }
        func real(_ index: Int32) -> Double { sqlite3_column_double(statement, index) }
        func blob(_ index: Int32) throws -> Data {
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let memory = sqlite3_column_blob(statement, index) else { throw VoiceBankError.storage }
            return Data(bytes: memory, count: count)
        }
    }
}
