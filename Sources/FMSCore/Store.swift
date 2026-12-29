import Foundation
import SQLite3

public enum StoreError: LocalizedError {
    case database(String)
    case newerVersion(Int)

    public var errorDescription: String? {
        switch self {
        case .database(let message): "The FMS database could not be used: \(message)"
        case .newerVersion(let v): "The FMS database (version \(v)) was made by a newer FMS. Update the app to open it."
        }
    }
}

/// Everything the app remembers. Rows hold Codable values as JSON; nothing queries inside them.
public actor Store {
    private let db: Connection

    public init(url: URL) throws {
        db = try Connection(url.path)
    }

    public func projects() throws -> [Project] {
        try db.run("SELECT data FROM projects ORDER BY rowid").map { try JSONDecoder().decode(Project.self, from: $0) }
    }

    /// Replaces all projects; on any failure the previous ones remain.
    public func save(_ projects: [Project]) throws {
        try db.transaction {
            try db.run("DELETE FROM projects")
            for p in projects {
                try db.run("INSERT INTO projects (id, data) VALUES (?, ?)", p.id.uuidString, JSONEncoder().encode(p))
            }
        }
    }

    public func record(_ op: FileOperation) throws {
        try db.run("INSERT INTO operations (id, date, data) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET date = excluded.date, data = excluded.data",
                   op.id.uuidString, op.date.timeIntervalSinceReferenceDate, JSONEncoder().encode(op))
    }

    public func operations(limit: Int) throws -> [FileOperation] {
        try db.run("SELECT data FROM operations ORDER BY date DESC, rowid DESC LIMIT ?", max(0, limit))
            .map { try JSONDecoder().decode(FileOperation.self, from: $0) }
    }

    public func setting(_ key: String) throws -> Data? {
        try db.run("SELECT value FROM settings WHERE key = ?", key).first
    }

    /// Passing nil removes the setting.
    public func setSetting(_ key: String, _ value: Data?) throws {
        if let value {
            try db.run("INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)", key, value)
        } else {
            try db.run("DELETE FROM settings WHERE key = ?", key)
        }
    }
}

/// Owns the SQLite handle so it closes with the actor. Only ever used from inside `Store`.
private final class Connection {
    private static let version = 1
    private var handle: OpaquePointer?

    // A throw from here still runs `deinit` (every property has a value), which closes the handle.
    init(_ path: String) throws {
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { throw failure() }
        sqlite3_busy_timeout(handle, 5000)
        // Check before anything writes: a newer or damaged file must be left as it is.
        let found = try number("PRAGMA user_version")
        guard found <= Self.version else { throw StoreError.newerVersion(found) }
        let ok = try text("PRAGMA quick_check")
        guard ok == "ok" else { throw StoreError.database(ok) }
        try run("PRAGMA journal_mode = WAL")
        try run("PRAGMA synchronous = FULL")
        if found < 1 {
            try transaction {
                try run("CREATE TABLE projects (id TEXT PRIMARY KEY, data BLOB NOT NULL)")
                try run("CREATE TABLE operations (id TEXT PRIMARY KEY, date REAL NOT NULL, data BLOB NOT NULL)")
                try run("CREATE TABLE settings (key TEXT PRIMARY KEY, value BLOB NOT NULL)")
                try run("PRAGMA user_version = 1")
            }
        }
    }

    deinit { sqlite3_close(handle) }

    func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) // the original error matters more
            throw error
        }
    }

    /// Runs one statement and returns the first column of every row as bytes.
    @discardableResult
    func run(_ sql: String, _ values: Any...) throws -> [Data] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in values.enumerated() {
            let index = Int32(i + 1)
            let code: Int32
            switch value {
            case let v as String: code = sqlite3_bind_text(statement, index, v, -1, transient)
            case let v as Int: code = sqlite3_bind_int64(statement, index, Int64(v))
            case let v as Double: code = sqlite3_bind_double(statement, index, v)
            case let v as Data where v.isEmpty: code = sqlite3_bind_zeroblob(statement, index, 0)
            case let v as Data:
                code = v.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient) }
            default: preconditionFailure("unsupported SQL value")
            }
            guard code == SQLITE_OK else { throw failure() }
        }
        var rows: [Data] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let bytes = sqlite3_column_blob(statement, 0)
                rows.append(bytes.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 0))) } ?? Data())
            case SQLITE_DONE: return rows
            default: throw failure()
            }
        }
    }

    private func text(_ sql: String) throws -> String {
        String(decoding: try run(sql).first ?? Data(), as: UTF8.self)
    }

    private func number(_ sql: String) throws -> Int {
        guard let n = Int(try text(sql)) else { throw StoreError.database("unreadable version") }
        return n
    }

    private func failure() -> StoreError {
        .database(String(cString: sqlite3_errmsg(handle)))
    }
}
