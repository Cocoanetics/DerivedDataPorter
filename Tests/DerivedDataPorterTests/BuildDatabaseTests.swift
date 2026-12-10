import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("llbuild's database")
struct BuildDatabaseTests {
    /// The value of a rule that removes stale files: its kind, the length of what follows in
    /// eight bytes, and the paths it expects, each ended by a zero byte.
    private func staleFiles(_ paths: [String]) -> [UInt8] {
        var list: [UInt8] = []
        for path in paths { list += bytes(path) + [0] }
        let length: [UInt8] = (0..<8).map { UInt8(truncatingIfNeeded: list.count >> ($0 * 8)) }
        return [0x07] + length + list
    }

    private func rules() -> [Fixture.Rule] {
        [
            .init(key: bytes("CP0:compile /w/pch-99/a.o"), signature: 11, value: [0x0a, 0x01]),
            .init(key: bytes("N/w/pch-99/a.o"), signature: UInt64(bitPattern: -5), value: [0x08]),
            .init(key: bytes("N<all>"), signature: 13, value: [0x01]),
            .init(key: bytes("N/w/main.c"), signature: 14, value: [0x03]),
            .init(key: bytes("C<stale>"), signature: 15, value: staleFiles(["/w/pch-99/a.o", "/w/pch-991/b.o"])),
            .init(key: bytes("Nrelative.o"), signature: 16, value: [0x08]),
            .init(key: bytes("T"), signature: 0, value: [0x0f]),
        ]
    }

    @Test("Signatures, values and the paths of nodes are read")
    func reads() throws {
        try withScratchFolder { folder in
            try makeBuildDatabase(at: folder + "/build.db", rules: rules())
            let database = try BuildDatabase(path: folder + "/build.db")
            #expect(
                try database.signatures() == [
                    "CP0:compile /w/pch-99/a.o": 11, "N/w/pch-99/a.o": UInt64(bitPattern: -5), "N<all>": 13,
                    "N/w/main.c": 14, "C<stale>": 15, "Nrelative.o": 16, "T": 0,
                ])
            // Only what is a path: every file the build read or wrote.
            #expect(try database.nodePaths().map(text).sorted() == ["/w/main.c", "/w/pch-99/a.o"])
            let values = try database.values()
            #expect(values.count == 7)
            #expect(values.first { text($0.key) == "N/w/main.c" }?.value == [0x03])
            #expect(throws: PorterError.self) { _ = try BuildDatabase(path: folder + "/missing.db") }
        }
    }

    @Test("Signatures and values are written for the rules they belong to")
    func writes() throws {
        try withScratchFolder { folder in
            try makeBuildDatabase(at: folder + "/build.db", rules: rules())
            let database = try BuildDatabase(path: folder + "/build.db")
            try database.setSignatures(["N<all>": 99, "N/w/main.c": UInt64.max, "Nunknown": 1])
            let id = try #require(try database.values().first { text($0.key) == "N<all>" }?.id)
            try database.setValues([(id: id, value: [0x01, 0x02, 0x00])])

            var expected = rules()
            expected[2].signature = 99
            expected[2].value = [0x01, 0x02, 0x00]
            expected[3].signature = UInt64.max
            #expect(
                try buildRules(in: folder + "/build.db")
                    == expected.sorted { $0.key.lexicographicallyPrecedes($1.key) })
        }
    }

    @Test("A name or a list of files takes a replacement of another length")
    func replacesResizing() throws {
        try withScratchFolder { folder in
            var rules = rules()
            // A value that holds the folder's name in a form that carries no length of its own.
            rules.append(.init(key: bytes("Nopaque"), signature: 17, value: [0x05] + bytes("pch-99")))
            try makeBuildDatabase(at: folder + "/build.db", rules: rules)
            let database = try BuildDatabase(path: folder + "/build.db")
            let folderNumber = PathMapping.Resizing(old: bytes("pch-99"), new: bytes("pch-100"))

            let skipped = try database.replaceResizing(finding: [folderNumber.old]) { folderNumber.apply(to: &$0) }
            #expect(skipped == 1)

            rules[0].key = bytes("CP0:compile /w/pch-100/a.o")
            rules[1].key = bytes("N/w/pch-100/a.o")
            // The list is one byte longer and says so; the folder with a longer number is another one.
            rules[4].value = staleFiles(["/w/pch-100/a.o", "/w/pch-991/b.o"])
            #expect(
                try buildRules(in: folder + "/build.db") == rules.sorted { $0.key.lexicographicallyPrecedes($1.key) })
            #expect(try database.signatures()["N/w/pch-100/a.o"] == UInt64(bitPattern: -5))

            // Nothing to find, nothing skipped.
            #expect(try database.replaceResizing(finding: [bytes("pch-77")]) { folderNumber.apply(to: &$0) } == 0)
        }
    }
}
