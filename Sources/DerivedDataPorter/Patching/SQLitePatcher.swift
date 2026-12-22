import Foundation

/// Path replacement inside SQLite databases, done through SQLite itself.
///
/// Patching the file as bytes would miss values that span several pages and would leave indexes
/// sorted for the old keys. Here every value that contains a path is read, rewritten in memory
/// and written back with an `UPDATE`, so SQLite keeps its own structures consistent.
enum SQLitePatcher {
    private typealias Cell = SQLiteConnection.Cell

    /// What every database begins with.
    static let magic = Array("SQLite format 3\0".utf8)

    static func isDatabase(_ path: String) -> Bool {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return MachOFile.read(0..<magic.count, from: descriptor) == magic
    }

    /// Replaces the patterns and path hashes in every table of the database; returns the number of
    /// replacements. The file keeps its modification time.
    static func patch(
        databaseAt path: String, patterns: [BytePattern], hashes: PathHashes = PathHashes()
    ) throws -> Int {
        var info = stat()
        lstat(path, &info)
        defer {
            var times = [info.st_atimespec, info.st_mtimespec]
            utimensat(AT_FDCWD, path, &times, 0)
        }

        let database = try SQLiteConnection(path: path)
        // A write-ahead log is folded into the main file first, so the sidecar never needs patching.
        try? database.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        try database.execute("BEGIN IMMEDIATE;")
        var replacements = 0
        for table in try tables(in: database) {
            for column in table.columns {
                replacements += try patch(
                    column: column, of: table, in: database, patterns: patterns, hashes: hashes)
            }
        }
        try database.execute("COMMIT;")
        // Pages the original database had already freed can still hold old paths; VACUUM drops them.
        try database.execute("VACUUM;")

        let verdict = try database.rows("PRAGMA integrity_check;").first?.first?.text ?? ""
        guard verdict == "ok" else { throw PorterError("Integrity check failed for \(path): \(verdict)") }
        return replacements
    }

    private struct Table {
        let name: String
        let columns: [String]
        /// Quoted expressions that address one row: `rowid`, or the primary key of a WITHOUT ROWID table.
        let identity: [String]
    }

    private static func tables(in database: SQLiteConnection) throws -> [Table] {
        let names = try database.rows(
            """
            SELECT name FROM sqlite_master
            WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND sql NOT LIKE 'CREATE VIRTUAL%'
            """
        ).compactMap { $0.first?.text }

        return try names.compactMap { name in
            let quotedName = SQLiteConnection.quoted(name)
            // table_info columns: cid, name, type, notnull, dflt_value, pk (position in the key, 0 if none).
            let info = try database.rows("PRAGMA table_info(\(quotedName))")
            let columns = info.compactMap { $0[1].text }
            var identity = ["rowid"]
            if !database.compiles("SELECT rowid FROM \(quotedName) LIMIT 0") {
                identity =
                    info
                    .filter { ($0[5].integer ?? 0) > 0 }
                    .sorted { ($0[5].integer ?? 0) < ($1[5].integer ?? 0) }
                    .compactMap { $0[1].text.map(SQLiteConnection.quoted) }
            }
            return identity.isEmpty ? nil : Table(name: name, columns: columns, identity: identity)
        }
    }

    /// How many patterns one query looks for. SQLite limits how deep an expression may nest.
    private static let patternsPerQuery = 40

    private static func patch(
        column: String, of table: Table, in database: SQLiteConnection, patterns: [BytePattern], hashes: PathHashes
    ) throws -> Int {
        let quotedTable = SQLiteConnection.quoted(table.name)
        let quotedColumn = SQLiteConnection.quoted(column)
        let condition = table.identity.enumerated()
            .map { "\($0.element) IS ?\($0.offset + 2)" }
            .joined(separator: " AND ")
        let update = "UPDATE \(quotedTable) SET \(quotedColumn) = ?1 WHERE \(condition)"

        // All affected rows are collected before the first update changes anything. One pass over
        // the table looks for many patterns: reading the rows is what takes the time.
        var affected: [[Cell]: Cell] = [:]
        // Rows are updated in the order the scan found them, which is the order of the table: in
        // the order of a dictionary, each update touches other pages than the one before, and a
        // large database takes several times as long, mostly spilling and journalling pages.
        var order: [[Cell]] = []
        let needles = patterns.map(\.old) + hashes.patterns.map(\.old)
        for start in stride(from: 0, to: needles.count, by: patternsPerQuery) {
            let chunk = needles[start..<min(start + patternsPerQuery, needles.count)]
            let found = (1...chunk.count)
                .map { "instr(CAST(\(quotedColumn) AS BLOB), ?\($0)) > 0" }
                .joined(separator: " OR ")
            let select = """
                SELECT \(quotedColumn), \(table.identity.joined(separator: ", ")) FROM \(quotedTable)
                WHERE \(found)
                """
            for row in try database.rows(select, chunk.map { .blob($0) }) {
                let identity = Array(row.dropFirst())
                if affected.updateValue(row[0], forKey: identity) == nil { order.append(identity) }
            }
        }

        var replacements = 0
        for identity in order {
            guard let value = affected[identity] else { continue }
            let patched: Cell
            switch value {
            case .text(var bytes):
                replacements += replace(patterns, hashes, in: &bytes)
                patched = .text(bytes)
            case .blob(var bytes):
                replacements += replace(patterns, hashes, in: &bytes)
                patched = .blob(bytes)
            default:
                continue
            }
            try database.rows(update, [patched] + identity)
        }
        return replacements
    }

    private static func replace(_ patterns: [BytePattern], _ hashes: PathHashes, in bytes: inout [UInt8]) -> Int {
        patterns.reduce(0) { $0 + $1.apply(to: &bytes) } + hashes.apply(to: &bytes)
    }
}
