import Foundation
import SQLite3

struct Row {
    let values: [String: Any]

    func string(_ key: String) -> String? { values[key] as? String }
    func int(_ key: String) -> Int? {
        if let v = values[key] as? Int64 { return Int(v) }
        if let v = values[key] as? Double { return Int(v) }
        return nil
    }
    func double(_ key: String) -> Double? {
        if let v = values[key] as? Double { return v }
        if let v = values[key] as? Int64 { return Double(v) }
        return nil
    }
}

/// Read-only access to the `tidywise` database. Writing is always done by the CLI.
final class Database {
    private var handle: OpaquePointer?
    /// Which file this connection has open – if the database is replaced, the connection has to be too.
    let inode: UInt64

    init?(url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        inode = UInt64(info.st_ino)
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        sqlite3_busy_timeout(handle, 2000)
    }

    deinit { sqlite3_close(handle) }

    /// A number that changes whenever someone else commits to the database. Asking costs next to nothing –
    /// that is how the app notices new data without reading all of it every few seconds.
    var dataVersion: Int64? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA data_version", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : nil
    }

    func query(_ sql: String) -> [Row] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        let count = sqlite3_column_count(stmt)
        let names = (0..<count).map { String(cString: sqlite3_column_name(stmt, $0)) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            var values: [String: Any] = [:]
            values.reserveCapacity(Int(count))
            for i in 0..<count {
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: values[names[Int(i)]] = sqlite3_column_int64(stmt, i)
                case SQLITE_FLOAT: values[names[Int(i)]] = sqlite3_column_double(stmt, i)
                case SQLITE_TEXT: values[names[Int(i)]] = String(cString: sqlite3_column_text(stmt, i))
                default: break
                }
            }
            rows.append(Row(values: values))
        }
        return rows
    }
}
