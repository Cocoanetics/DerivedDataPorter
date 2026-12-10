import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("SQLite databases")
struct SQLitePatcherTests {
    private typealias Cell = SQLiteConnection.Cell

    private let patterns = [
        BytePattern(
            old: bytes("/work/AppA"), new: bytes("/work/AppB"), siblings: .init(ofOld: [bytes("Shared")]))
    ]

    private func textCell(_ string: String) -> Cell { .text(bytes(string)) }

    @Test("A database is told by what its file begins with")
    func isDatabase() throws {
        try withScratchFolder { folder in
            try makeDatabase(at: folder + "/build.db", "CREATE TABLE t (a);")
            try write("SQLite format 2 and some more text", to: folder + "/text")
            try write("SQLite", to: folder + "/short")
            try write([UInt8](), to: folder + "/empty")
            #expect(SQLitePatcher.isDatabase(folder + "/build.db"))
            #expect(!SQLitePatcher.isDatabase(folder + "/text"))
            #expect(!SQLitePatcher.isDatabase(folder + "/short"))
            #expect(!SQLitePatcher.isDatabase(folder + "/empty"))
            #expect(!SQLitePatcher.isDatabase(folder + "/missing"))
            #expect(throws: PorterError.self) {
                _ = try SQLitePatcher.patch(databaseAt: folder + "/text", patterns: patterns)
            }
        }
    }

    @Test("Text and binary values are replaced, an index is kept in order, the file keeps its time")
    func replacesValues() throws {
        try withScratchFolder { folder in
            let path = folder + "/build.db"
            try makeDatabase(
                at: path,
                """
                CREATE TABLE key_names (id INTEGER PRIMARY KEY, key BLOB UNIQUE NOT NULL);
                CREATE TABLE notes (name TEXT, size INTEGER, ratio REAL, extra);
                CREATE INDEX notes_by_name ON notes (name);
                INSERT INTO key_names VALUES (1, CAST('N/work/AppA/main.c' AS BLOB));
                INSERT INTO key_names VALUES (2, CAST('N/work/AppAShared/lib.c' AS BLOB));
                INSERT INTO notes VALUES ('/work/AppA/a.txt', 7, 0.5, NULL);
                INSERT INTO notes VALUES ('/other/b.txt', 8, 1.5, '/work/AppA');
                INSERT INTO notes VALUES ('/work/AppAShared/c.txt', 9, 2.5, 10);
                """)
            // A value with bytes that are no text, and two paths in it.
            let binary: [UInt8] = [0x00, 0xff] + bytes("/work/AppA") + [0x00] + bytes("/work/AppA/x") + [0xfe]
            do {
                let database = try SQLiteConnection(path: path)
                try database.rows("INSERT INTO key_names VALUES (3, ?1)", [.blob(binary)])
            }
            try setModificationTime(of: path, seconds: 1_700_000_000)
            let before = try FileState(path)

            #expect(try SQLitePatcher.patch(databaseAt: path, patterns: patterns) == 5)

            let database = try SQLiteConnection(path: path)
            #expect(
                try database.rows("SELECT key FROM key_names ORDER BY id") == [
                    [.blob(bytes("N/work/AppB/main.c"))], [.blob(bytes("N/work/AppAShared/lib.c"))],
                    [.blob([0x00, 0xff] + bytes("/work/AppB") + [0x00] + bytes("/work/AppB/x") + [0xfe])],
                ])
            #expect(
                try database.rows("SELECT name, size, ratio, extra FROM notes ORDER BY size") == [
                    [textCell("/work/AppB/a.txt"), .integer(7), .real(0.5), .null],
                    [textCell("/other/b.txt"), .integer(8), .real(1.5), textCell("/work/AppB")],
                    [textCell("/work/AppAShared/c.txt"), .integer(9), .real(2.5), .integer(10)],
                ])
            // Both are looked up in an index, which has to be sorted for the new values.
            #expect(
                try database.rows(
                    "SELECT size FROM notes INDEXED BY notes_by_name WHERE name = ?1", [textCell("/work/AppB/a.txt")])
                    == [[.integer(7)]])
            #expect(
                try database.rows("SELECT id FROM key_names WHERE key = ?1", [.blob(bytes("N/work/AppB/main.c"))])
                    == [[.integer(1)]])
            #expect(try database.rows("PRAGMA integrity_check") == [[textCell("ok")]])

            let after = try FileState(path)
            #expect(after.modified == before.modified)
            #expect(after.inode == before.inode)
            let file = try contents(of: path)
            #expect(!file.contains(bytes("/work/AppA/")))
            #expect(file.contains(bytes("/work/AppAShared/lib.c")))
        }
    }

    @Test("A table without row numbers is addressed by its key, which is replaced as well")
    func replacesKeys() throws {
        try withScratchFolder { folder in
            let path = folder + "/outputs.db"
            try makeDatabase(
                at: path,
                """
                CREATE TABLE outputs (path TEXT, kind INTEGER, note TEXT, PRIMARY KEY (path, kind)) WITHOUT ROWID;
                INSERT INTO outputs VALUES ('/work/AppA/a.o', 1, 'object of /work/AppA/a.c');
                INSERT INTO outputs VALUES ('/work/AppA/a.o', 2, NULL);
                INSERT INTO outputs VALUES ('/elsewhere/b.o', 1, 'x');
                """)
            #expect(try SQLitePatcher.patch(databaseAt: path, patterns: patterns) == 3)
            let database = try SQLiteConnection(path: path)
            #expect(
                try database.rows("SELECT path, kind, note FROM outputs ORDER BY path, kind") == [
                    [textCell("/elsewhere/b.o"), .integer(1), textCell("x")],
                    [textCell("/work/AppB/a.o"), .integer(1), textCell("object of /work/AppB/a.c")],
                    [textCell("/work/AppB/a.o"), .integer(2), .null],
                ])
        }
    }

    @Test("More patterns than one query looks for are all replaced, and hashes of paths with them")
    func manyPatterns() throws {
        try withScratchFolder { folder in
            let path = folder + "/many.db"
            let numbers = Array(10..<95)
            try makeDatabase(
                at: path,
                "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT);"
                    + numbers.map { "INSERT INTO t VALUES (\($0), '/work/Folder-\($0)/file');" }.joined())
            let many = numbers.map {
                BytePattern(old: bytes("/work/Folder-\($0)"), new: bytes("/work/Target-\($0)"))
            }

            let source = "/work/Folder-10/http.c"
            let oldHash = text(md5Hex(bytes(source)))
            let newHash = text(md5Hex(bytes("/work/Target-10/http.c")))
            let hashes = PathHashes(nodes: [bytes(source), bytes("/build/http-\(oldHash).o")]) {
                $0.replacingOccurrences(of: "/work/Folder-", with: "/work/Target-")
            }
            do {
                let database = try SQLiteConnection(path: path)
                try database.rows("INSERT INTO t VALUES (1, ?1)", [textCell("/build/http-\(oldHash).o")])
            }

            #expect(try SQLitePatcher.patch(databaseAt: path, patterns: many, hashes: hashes) == numbers.count + 1)
            let database = try SQLiteConnection(path: path)
            #expect(
                try database.rows("SELECT v FROM t ORDER BY id")
                    == [[textCell("/build/http-\(newHash).o")]]
                    + numbers.map { [textCell("/work/Target-\($0)/file")] })
        }
    }

    @Test("What a deleted row left behind in the file is gone as well")
    func dropsFreedPages() throws {
        try withScratchFolder { folder in
            let path = folder + "/freed.db"
            let rows = (0..<400).map { "INSERT INTO t VALUES ('/work/AppA/Sources/file-\($0).c');" }.joined()
            try makeDatabase(
                at: path,
                "PRAGMA secure_delete = OFF; CREATE TABLE t (v TEXT);" + rows
                    + "DELETE FROM t; INSERT INTO t VALUES ('kept');")
            try #require(try contents(of: path).contains(bytes("/work/AppA/Sources")))

            #expect(try SQLitePatcher.patch(databaseAt: path, patterns: patterns) == 0)
            #expect(!(try contents(of: path)).contains(bytes("/work/AppA/Sources")))
            #expect(try SQLiteConnection(path: path).rows("SELECT v FROM t") == [[textCell("kept")]])
        }
    }
}

@Suite("Connections to SQLite")
struct SQLiteConnectionTests {
    @Test("A file that cannot be opened is an error, and the attempt leaves the connections of others alone")
    func failedOpen() throws {
        try withScratchFolder { root in
            try makeDatabase(at: root + "/good.db", "CREATE TABLE t (a TEXT); INSERT INTO t VALUES ('x');")
            #expect(throws: PorterError.self) { try SQLiteConnection(path: root + "/missing.db") }
            // SQLite hands out a connection even for a file it cannot open. Were that one closed
            // twice, the second time would close whichever connection was given its memory in
            // between: one that somebody else has just opened.
            let tally = Tally()
            DispatchQueue.concurrentPerform(iterations: 8) { worker in
                for _ in 0..<1_000 {
                    if worker.isMultiple(of: 2) {
                        if (try? SQLiteConnection(path: root + "/missing.db")) != nil { tally.add("opened") }
                    } else {
                        let rows = try? SQLiteConnection(path: root + "/good.db").rows("SELECT a FROM t")
                        if rows != [[.text(bytes("x"))]] { tally.add("disturbed") }
                    }
                }
            }
            #expect(tally["opened"] == 0)
            #expect(tally["disturbed"] == 0)
        }
    }
}
