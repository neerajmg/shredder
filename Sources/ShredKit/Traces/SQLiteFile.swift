import Foundation
import SQLite3

/// Minimal SQLite access for history databases. Deletions run with
/// secure_delete (freed space is zeroed) followed by VACUUM and a WAL
/// checkpoint, so deleted rows don't linger in free pages or the log.
final class SQLiteFile {
    private var db: OpaquePointer?
    private(set) var lastError = ""
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Nil if the file can't be opened or read (often: no Full Disk Access).
    init?(_ path: String, readOnly: Bool) {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 3000)
        // Access is checked by macOS on the first read, not on open.
        guard count("SELECT COUNT(*) FROM sqlite_master") != nil else {
            sqlite3_close(db)
            db = nil
            return nil
        }
    }

    deinit { sqlite3_close(db) }

    private func prepare(_ sql: String, _ parameters: [String]) -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            lastError = String(cString: sqlite3_errmsg(db))
            return nil
        }
        for (index, value) in parameters.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, Self.transient)
        }
        return statement
    }

    func count(_ sql: String, _ parameters: [String] = []) -> Int? {
        guard let statement = prepare(sql, parameters) else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            lastError = String(cString: sqlite3_errmsg(db))
            return nil
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func execute(_ sql: String, _ parameters: [String] = []) -> Bool {
        guard let statement = prepare(sql, parameters) else { return false }
        defer { sqlite3_finalize(statement) }
        var rc = sqlite3_step(statement)
        while rc == SQLITE_ROW { rc = sqlite3_step(statement) }
        if rc != SQLITE_DONE { lastError = String(cString: sqlite3_errmsg(db)) }
        return rc == SQLITE_DONE
    }

    /// Deletes matching rows (all rows when `clause` is nil). Returns the
    /// number deleted, or nil on error (for example, the table doesn't exist).
    func secureDelete(table: String, where clause: String?, parameters: [String]) -> Int? {
        _ = execute("PRAGMA secure_delete = ON")
        let sql = "DELETE FROM \(table)" + (clause.map { " WHERE \($0)" } ?? "")
        guard execute(sql, parameters) else { return nil }
        let deleted = Int(sqlite3_changes(db))
        if deleted > 0 {
            _ = execute("VACUUM")
            _ = execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        return deleted
    }

    /// Escapes LIKE wildcards in user text (used with ESCAPE '\').
    static func escapeLike(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
