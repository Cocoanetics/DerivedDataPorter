import Foundation
import SQLiteSwiftCSQLite

/// A thin wrapper around a SQLite handle, binary-safe for text and blob values.
final class SQLiteConnection {
    /// One value as stored, so that it can be written back with the type it had.
    enum Cell: Hashable {
        case null
        case integer(Int64)
        case real(Double)
        case text([UInt8])
        case blob([UInt8])
    }

    private var handle: OpaquePointer?
    private let path: String
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String, readOnly: Bool = false) throws {
        self.path = path
        guard sqlite3_open_v2(path, &handle, readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE, nil) == SQLITE_OK
        else {
            // SQLite hands out a connection even for a file it cannot open. It is closed here and
            // forgotten: `deinit` runs for an initializer that throws as well, and a connection
            // that is closed twice takes along whichever one was given its memory in between.
            sqlite3_close(handle)
            handle = nil
            throw PorterError("Cannot open database \(path)")
        }
    }

    deinit { sqlite3_close(handle) }

    /// Quotes a table or column name.
    static func quoted(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Whether the statement compiles, which is how optional schema features are probed.
    func compiles(_ sql: String) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        return sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK
    }

    /// Runs statements that return nothing.
    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure(sql) }
    }

    /// Runs one statement and returns its rows; also used for updates, which return none.
    @discardableResult
    func rows(_ sql: String, _ parameters: [Cell] = []) throws -> [[Cell]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure(sql) }
        defer { sqlite3_finalize(statement) }
        for (offset, parameter) in parameters.enumerated() { bind(parameter, to: statement, at: Int32(offset + 1)) }

        var result: [[Cell]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                result.append((0..<sqlite3_column_count(statement)).map { cell(of: statement, at: $0) })
            case SQLITE_DONE:
                return result
            default:
                throw failure(sql)
            }
        }
    }

    private func failure(_ sql: String) -> PorterError {
        PorterError("\(path): \(String(cString: sqlite3_errmsg(handle))) in “\(sql)”")
    }

    private func cell(of statement: OpaquePointer?, at column: Int32) -> Cell {
        func bytes() -> [UInt8] {
            let count = Int(sqlite3_column_bytes(statement, column))
            guard let start = sqlite3_column_blob(statement, column) else { return [] }
            return [UInt8](UnsafeRawBufferPointer(start: start, count: count))
        }
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL: return .null
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT: return .text(bytes())
        default: return .blob(bytes())
        }
    }

    private func bind(_ cell: Cell, to statement: OpaquePointer?, at index: Int32) {
        switch cell {
        case .null:
            sqlite3_bind_null(statement, index)
        case .integer(let number):
            sqlite3_bind_int64(statement, index, number)
        case .real(let number):
            sqlite3_bind_double(statement, index, number)
        case .blob(let bytes):
            sqlite3_bind_blob(statement, index, bytes, Int32(bytes.count), Self.transient)
        case .text(let bytes):
            bytes.withUnsafeBufferPointer { buffer in
                buffer.withMemoryRebound(to: CChar.self) {
                    _ = sqlite3_bind_text(statement, index, $0.baseAddress, Int32($0.count), Self.transient)
                }
            }
        }
    }
}

extension SQLiteConnection.Cell {
    var text: String? {
        if case .text(let bytes) = self { return String(decoding: bytes, as: UTF8.self) }
        return nil
    }

    var integer: Int64? {
        if case .integer(let number) = self { return number }
        return nil
    }

    /// The bytes of a text or blob value; empty for anything else.
    var bytes: [UInt8] {
        switch self {
        case .text(let bytes), .blob(let bytes): return bytes
        default: return []
        }
    }
}
