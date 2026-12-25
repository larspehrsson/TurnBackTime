import Foundation
import SQLite3

enum SQLValue {
    case int(Int64)
    case text(String)
    case blob(Data)
    case null

    static func optional(_ v: Int64?) -> SQLValue { v.map(SQLValue.int) ?? .null }
    static func optional(_ v: String?) -> SQLValue { v.map(SQLValue.text) ?? .null }
}

/// A thin layer over SQLite. Prepared statements are kept, because the same few run
/// hundreds of thousands of times per backup.
final class Database {
    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(path: String, readOnly: Bool = false) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
            let error = failure("Can't open \(path)")
            sqlite3_close_v2(handle)
            throw error
        }
        sqlite3_busy_timeout(handle, 10_000)
        try script("PRAGMA trusted_schema=OFF")
    }

    deinit { close() }

    func close() {
        statements.values.forEach { sqlite3_finalize($0) }
        statements.removeAll()
        sqlite3_close_v2(handle)
        handle = nil
    }

    private func failure(_ what: String) -> BackupError {
        // With a code, a full disk isn't taken for damage on the share.
        BackupError("\(what): \(handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory")", code: sqlite3_errcode(handle) == SQLITE_FULL ? ENOSPC : nil)
    }

    func script(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure("Database error") }
    }

    struct Row {
        fileprivate let s: OpaquePointer
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(s, i) }
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(s, i) == SQLITE_NULL }
        func optionalInt(_ i: Int32) -> Int64? { isNull(i) ? nil : int(i) }
        func text(_ i: Int32) -> String { sqlite3_column_text(s, i).map { String(cString: $0) } ?? "" }
        func optionalText(_ i: Int32) -> String? { isNull(i) ? nil : text(i) }
        func double(_ i: Int32) -> Double { sqlite3_column_double(s, i) }
        func blob(_ i: Int32) -> Data {
            guard let p = sqlite3_column_blob(s, i) else { return Data() }
            return Data(bytes: p, count: Int(sqlite3_column_bytes(s, i)))
        }
    }

    @discardableResult
    func query<T>(_ sql: String, _ values: [SQLValue] = [], _ map: (Row) throws -> T) throws -> [T] {
        let s: OpaquePointer
        if let cached = statements[sql] {
            s = cached
        } else {
            var made: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &made, nil) == SQLITE_OK, let made
            else { throw failure("Database error") }
            statements[sql] = made
            s = made
        }
        defer { sqlite3_reset(s); sqlite3_clear_bindings(s) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in values.enumerated() {
            let n = Int32(i + 1)
            let result: Int32
            switch value {
            case .int(let v): result = sqlite3_bind_int64(s, n, v)
            case .text(let v): result = sqlite3_bind_text(s, n, v, -1, transient)
            case .blob(let v):
                result = v.withUnsafeBytes { sqlite3_bind_blob(s, n, $0.baseAddress, Int32($0.count), transient) }
            case .null: result = sqlite3_bind_null(s, n)
            }
            guard result == SQLITE_OK else { throw failure("Database error") }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(s) {
            case SQLITE_ROW: rows.append(try map(Row(s: s)))
            case SQLITE_DONE: return rows
            default: throw failure("Database error")
            }
        }
    }

    func run(_ sql: String, _ values: [SQLValue] = []) throws { try query(sql, values) { _ in } }

    func number(_ sql: String, _ values: [SQLValue] = []) throws -> Int64? {
        try query(sql, values) { $0.optionalInt(0) }.first ?? nil
    }

    var lastID: Int64 { sqlite3_last_insert_rowid(handle) }
    var changes: Int64 { sqlite3_changes64(handle) }
}
