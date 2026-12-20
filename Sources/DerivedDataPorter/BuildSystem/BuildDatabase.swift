import Foundation

/// Reads and writes the rule table of llbuild's `build.db`.
struct BuildDatabase {
    private let connection: SQLiteConnection

    init(path: String, readOnly: Bool = false) throws {
        connection = try SQLiteConnection(path: path, readOnly: readOnly)
    }

    /// Rule key (kind letter plus name) to stored signature.
    func signatures() throws -> [String: UInt64] {
        let rows = try connection.rows(
            "SELECT k.key, r.signature FROM rule_results r JOIN key_names k ON k.id = r.key_id")
        var result: [String: UInt64] = [:]
        for row in rows {
            guard let key = row[0].text, let signature = row[1].integer else { continue }
            result[key] = UInt64(bitPattern: signature)
        }
        return result
    }

    /// The names of llbuild's nodes that are paths: every file the build read or wrote.
    func nodePaths() throws -> [[UInt8]] {
        try connection.rows("SELECT key FROM key_names").compactMap { row in
            let key = row[0].bytes
            return key.starts(with: [UInt8(ascii: "N"), UInt8(ascii: "/")]) ? Array(key.dropFirst()) : nil
        }
    }

    /// Every rule's key and stored value, with the row it is in.
    func values() throws -> [(id: Int64, key: [UInt8], value: [UInt8])] {
        try connection.rows("SELECT r.key_id, k.key, r.value FROM rule_results r JOIN key_names k ON k.id = r.key_id")
            .compactMap { row in
                guard let id = row[0].integer else { return nil }
                return (id, row[1].bytes, row[2].bytes)
            }
    }

    func setValues(_ values: [(id: Int64, value: [UInt8])]) throws {
        try connection.execute("BEGIN;")
        for (id, value) in values {
            try connection.rows("UPDATE rule_results SET value = ?1 WHERE key_id = ?2", [.blob(value), .integer(id)])
        }
        try connection.execute("COMMIT;")
    }

    /// Lets `replace` rewrite the names of rules and the lists of files that stale-file-removal
    /// rules keep, wherever one of `needles` occurs, to whatever length. Returns how many values
    /// hold a needle in a form that cannot take another length; those stay as they are.
    func replaceResizing(finding needles: [[UInt8]], _ replace: (inout [UInt8]) -> Int) throws -> Int {
        var skipped = 0
        try connection.execute("BEGIN;")
        for needle in needles {
            let names = try connection.rows(
                "SELECT id, key FROM key_names WHERE instr(CAST(key AS BLOB), ?1) > 0", [.blob(needle)])
            for row in names {
                var bytes = row[1].bytes
                guard replace(&bytes) > 0 else { continue }
                var name = SQLiteConnection.Cell.text(bytes)
                if case .blob = row[1] { name = .blob(bytes) }
                try connection.rows("UPDATE key_names SET key = ?1 WHERE id = ?2", [name, row[0]])
            }
            let values = try connection.rows(
                "SELECT key_id, value FROM rule_results WHERE instr(CAST(value AS BLOB), ?1) > 0", [.blob(needle)])
            for row in values {
                // The kind of value in one byte, the length of the list in eight, then the
                // paths, each ended by a zero byte.
                let value = row[1].bytes
                let length = value.dropFirst().prefix(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard value.count >= 9, length == UInt64(value.count - 9) else {
                    skipped += 1
                    continue
                }
                var list = Array(value[9...])
                guard replace(&list) > 0 else { continue }
                let head = [value[0]] + (0..<8).map { UInt8(truncatingIfNeeded: list.count >> ($0 * 8)) }
                try connection.rows(
                    "UPDATE rule_results SET value = ?1 WHERE key_id = ?2", [.blob(head + list), row[0]])
            }
        }
        try connection.execute("COMMIT;")
        return skipped
    }

    func setSignatures(_ signatures: [String: UInt64]) throws {
        try connection.execute("BEGIN;")
        for (key, signature) in signatures {
            try connection.rows(
                "UPDATE rule_results SET signature = ?1 WHERE key_id = (SELECT id FROM key_names WHERE key = ?2)",
                [.integer(Int64(bitPattern: signature)), .text(Array(key.utf8))])
        }
        try connection.execute("COMMIT;")
    }
}
