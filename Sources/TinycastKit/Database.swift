import Foundation
import SQLite3

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum DatabaseError: Error, CustomStringConvertible {
    case open(String)
    case prepare(String)
    case step(String)

    public var description: String {
        switch self {
        case .open(let m): return "sqlite open: \(m)"
        case .prepare(let m): return "sqlite prepare: \(m)"
        case .step(let m): return "sqlite step: \(m)"
        }
    }
}

/// A very small SQLite wrapper — enough for the three tables this app owns.
public final class Database {
    private var handle: OpaquePointer?

    public init(path: String, readOnly: Bool = false) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        if sqlite3_open_v2(path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(handle)
            throw DatabaseError.open("\(path): \(message)")
        }
        // A read-only connection cannot switch journal mode; asking it to would
        // throw and make the database look empty.
        if !readOnly { try execute("PRAGMA journal_mode=WAL;") }
        try execute("PRAGMA busy_timeout=3000;")
    }

    deinit { sqlite3_close(handle) }

    public func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(error)
            throw DatabaseError.step(message)
        }
    }

    public func lastInsertRowID() -> Int64 { sqlite3_last_insert_rowid(handle) }

    @discardableResult
    public func run(_ sql: String, _ bindings: [Any?] = []) throws -> Int {
        let statement = try prepare(sql, bindings)
        defer { statement.finalize() }
        let result = sqlite3_step(statement.raw)
        guard result == SQLITE_DONE || result == SQLITE_ROW else {
            throw DatabaseError.step(String(cString: sqlite3_errmsg(handle)))
        }
        return Int(sqlite3_changes(handle))
    }

    public func rows<T>(_ sql: String, _ bindings: [Any?] = [], _ map: (Row) -> T) throws -> [T] {
        let statement = try prepare(sql, bindings)
        defer { statement.finalize() }
        var out: [T] = []
        while true {
            let step = sqlite3_step(statement.raw)
            if step == SQLITE_ROW { out.append(map(Row(raw: statement.raw))) }
            else if step == SQLITE_DONE { break }
            else { throw DatabaseError.step(String(cString: sqlite3_errmsg(handle))) }
        }
        return out
    }

    public func scalarInt(_ sql: String, _ bindings: [Any?] = []) throws -> Int {
        try rows(sql, bindings) { Int($0.int(0)) }.first ?? 0
    }

    private func prepare(_ sql: String, _ bindings: [Any?]) throws -> Statement {
        var raw: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &raw, nil) == SQLITE_OK, let raw else {
            throw DatabaseError.prepare(String(cString: sqlite3_errmsg(handle)))
        }
        let statement = Statement(raw: raw)
        for (index, value) in bindings.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case nil:
                sqlite3_bind_null(raw, position)
            case let value as String:
                sqlite3_bind_text(raw, position, value, -1, transient)
            case let value as Double:
                sqlite3_bind_double(raw, position, value)
            case let value as Int:
                sqlite3_bind_int64(raw, position, Int64(value))
            case let value as Int64:
                sqlite3_bind_int64(raw, position, value)
            case let value as Bool:
                sqlite3_bind_int(raw, position, value ? 1 : 0)
            default:
                sqlite3_bind_text(raw, position, String(describing: value), -1, transient)
            }
        }
        return statement
    }

    /// Online backup, so an open WAL database (Tinycast is running) is copied
    /// consistently instead of by file copy.
    public static func backup(from sourcePath: String, to destinationPath: String) throws {
        var source: OpaquePointer?
        if sqlite3_open_v2(sourcePath, &source, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
            let message = source.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(source)
            throw DatabaseError.open("\(sourcePath): \(message)")
        }
        defer { sqlite3_close(source) }

        var destination: OpaquePointer?
        if sqlite3_open_v2(destinationPath, &destination, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) != SQLITE_OK {
            let message = destination.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(destination)
            throw DatabaseError.open("\(destinationPath): \(message)")
        }
        defer { sqlite3_close(destination) }

        guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
            throw DatabaseError.step("backup init failed")
        }
        sqlite3_backup_step(backup, -1)
        let result = sqlite3_backup_finish(backup)
        if result != SQLITE_OK { throw DatabaseError.step("backup failed (\(result))") }
    }
}

public struct Row {
    let raw: OpaquePointer?

    public func string(_ index: Int32) -> String? {
        guard sqlite3_column_type(raw, index) != SQLITE_NULL,
              let text = sqlite3_column_text(raw, index) else { return nil }
        return String(cString: text)
    }

    public func double(_ index: Int32) -> Double? {
        guard sqlite3_column_type(raw, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(raw, index)
    }

    public func int(_ index: Int32) -> Int64 {
        sqlite3_column_int64(raw, index)
    }
}

private final class Statement {
    let raw: OpaquePointer?
    init(raw: OpaquePointer?) { self.raw = raw }
    func finalize() { sqlite3_finalize(raw) }
}
