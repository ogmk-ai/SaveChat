import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct SQLiteError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Minimal read-oriented SQLite wrapper.
final class SQLiteDatabase {
    private var handle: OpaquePointer?

    init(path: String, readOnly: Bool = true) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        if sqlite3_open_v2(path, &handle, flags, nil) != SQLITE_OK {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            handle = nil
            throw SQLiteError(message: "Could not open database at \(path): \(msg)")
        }
    }

    deinit {
        sqlite3_close(handle)
    }

    /// Column names of a table, used to adapt to schema differences between macOS versions.
    func columns(of table: String) -> Set<String> {
        var result = Set<String>()
        try? query("PRAGMA table_info(\(table))") { row in
            if let name = row.string("name") { result.insert(name) }
        }
        return result
    }

    func tableExists(_ table: String) -> Bool {
        var found = false
        try? query("SELECT name FROM sqlite_master WHERE type='table' AND name=?", [.text(table)]) { _ in
            found = true
        }
        return found
    }

    enum Value {
        case int(Int64)
        case text(String)
        case null
    }

    func query(_ sql: String, _ params: [Value] = [], row handler: (Row) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteError(message: "SQL error: \(String(cString: sqlite3_errmsg(handle)))\n\(sql)")
        }
        defer { sqlite3_finalize(stmt) }

        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, SQLITE_TRANSIENT)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }

        var names: [String: Int32] = [:]
        for i in 0..<sqlite3_column_count(stmt) {
            names[String(cString: sqlite3_column_name(stmt, i))] = i
        }
        let row = Row(stmt: stmt, names: names)

        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                try handler(row)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw SQLiteError(message: "SQL step error: \(String(cString: sqlite3_errmsg(handle)))")
            }
        }
    }

    struct Row {
        fileprivate let stmt: OpaquePointer
        fileprivate let names: [String: Int32]

        private func index(_ name: String) -> Int32? { names[name] }

        func isNull(_ name: String) -> Bool {
            guard let i = index(name) else { return true }
            return sqlite3_column_type(stmt, i) == SQLITE_NULL
        }

        func int(_ name: String) -> Int64 {
            guard let i = index(name) else { return 0 }
            return sqlite3_column_int64(stmt, i)
        }

        func double(_ name: String) -> Double {
            guard let i = index(name) else { return 0 }
            return sqlite3_column_double(stmt, i)
        }

        func string(_ name: String) -> String? {
            guard let i = index(name), sqlite3_column_type(stmt, i) != SQLITE_NULL,
                  let c = sqlite3_column_text(stmt, i) else { return nil }
            return String(cString: c)
        }

        func data(_ name: String) -> Data? {
            guard let i = index(name), sqlite3_column_type(stmt, i) != SQLITE_NULL else { return nil }
            let count = Int(sqlite3_column_bytes(stmt, i))
            guard count > 0, let bytes = sqlite3_column_blob(stmt, i) else { return nil }
            return Data(bytes: bytes, count: count)
        }
    }
}
