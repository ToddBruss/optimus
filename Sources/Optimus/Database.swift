import Foundation
import SQLite3

struct DatabaseError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// A thin wrapper over the system SQLite. Each record is one row: a few indexed columns for
/// lookup, plus the full record as JSON so new fields never need a schema migration.
final class Database {
    private var handle: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            throw DatabaseError(message: "Could not open the database: \(lastError)")
        }
        // WAL keeps writes fast and the file consistent if the app is killed mid-write.
        try run("PRAGMA journal_mode=WAL")
        try run("PRAGMA synchronous=NORMAL")
        try run("CREATE TABLE IF NOT EXISTS projects (id TEXT PRIMARY KEY, name TEXT, body TEXT NOT NULL)")
        try run("""
            CREATE TABLE IF NOT EXISTS tasks (
                id TEXT PRIMARY KEY, project_id TEXT, title TEXT, status TEXT,
                created_at REAL, updated_at REAL, body TEXT NOT NULL)
            """)
        try run("CREATE INDEX IF NOT EXISTS tasks_by_project ON tasks(project_id, created_at)")
        try run("CREATE INDEX IF NOT EXISTS tasks_by_status ON tasks(status)")
        try run("CREATE TABLE IF NOT EXISTS schedules (id TEXT PRIMARY KEY, project_id TEXT, name TEXT, body TEXT NOT NULL)")
        try run("CREATE TABLE IF NOT EXISTS settings (id TEXT PRIMARY KEY, body TEXT NOT NULL)")
    }

    deinit { sqlite3_close(handle) }

    private var lastError: String { handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error" }

    /// Runs one statement. Binds may be String, Double, Int or nil.
    func run(_ sql: String, _ binds: [Any?] = []) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError(message: lastError)
        }
        defer { sqlite3_finalize(statement) }
        bind(binds, to: statement)
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW { code = sqlite3_step(statement) }
        guard code == SQLITE_DONE else { throw DatabaseError(message: lastError) }
    }

    /// Returns (id, body) for every row of a table, in insertion order.
    func records(in table: String) throws -> [(id: String, body: Data)] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT id, body FROM \(table) ORDER BY rowid", -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError(message: lastError)
        }
        defer { sqlite3_finalize(statement) }
        var result: [(String, Data)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = sqlite3_column_text(statement, 0), let body = sqlite3_column_text(statement, 1) else { continue }
            result.append((String(cString: id), Data(String(cString: body).utf8)))
        }
        return result
    }

    func transaction(_ work: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try work()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func bind(_ values: [Any?], to statement: OpaquePointer?) {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let text as String: sqlite3_bind_text(statement, index, text, -1, transient)
            case let number as Double: sqlite3_bind_double(statement, index, number)
            case let number as Int: sqlite3_bind_int64(statement, index, Int64(number))
            default: sqlite3_bind_null(statement, index)
            }
        }
    }
}
