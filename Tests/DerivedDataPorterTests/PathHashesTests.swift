import Testing

@testable import DerivedDataPorter

@Suite("Hashes of paths in file names")
struct PathHashesTests {
    private func hash(_ path: String) -> String { text(md5Hex(bytes(path))) }

    private let source = "/work/AppA/Sources/net/http.c"
    private let twin = "/work/AppA/Sources/web/http.c"
    private let outside = "/toolchain/share/http.c"
    private let unhashed = "/work/AppA/Sources/main.c"
    private let stranger = "0123456789abcdef0123456789abcdef"

    private func moved(_ path: String) -> String { path.replacingOccurrences(of: "/work/AppA", with: "/work/AppB") }

    /// What a build knows: sources, and outputs that carry the hash of a source in their names.
    private func hashes() -> PathHashes {
        let nodes = [
            source, twin, outside, unhashed, "<target-Tool>",
            "/work/AppA/build/http-\(hash(source)).o",
            "/work/AppA/build/http-\(hash(twin))",
            "/work/AppA/build/http-\(hash(outside)).o",
            "/work/AppA/build/http-\(stranger).o",
            "/work/AppA/build-\(hash(unhashed))/main.o",
        ]
        return PathHashes(nodes: nodes.map(bytes), newPath: moved)
    }

    @Test("Only the hash of a path that moves and that a file name carries is replaced")
    func collects() {
        let hashes = hashes()
        #expect(hashes.count == 2)
        #expect(!hashes.isEmpty)
        #expect(
            Set(hashes.patterns.map { text($0.old) + " " + text($0.new) }) == [
                "-\(hash(source)) -\(hash(moved(source)))", "-\(hash(twin)) -\(hash(moved(twin)))",
            ])

        #expect(PathHashes().isEmpty)
        #expect(PathHashes(nodes: [bytes(source), bytes(twin)], newPath: moved).isEmpty)
    }

    @Test("A file name gets the hash of the new path")
    func replacesInNames() {
        let hashes = hashes()
        #expect(hashes.replacing(inName: "http-\(hash(source)).o") == "http-\(hash(moved(source))).o")
        #expect(hashes.replacing(inName: "http-\(hash(twin))") == "http-\(hash(moved(twin)))")
        #expect(hashes.replacing(inName: "http-\(hash(source)).swiftdeps~") == "http-\(hash(moved(source))).swiftdeps~")
        // The file outside did not move, the next hash is no one's, and the last is not written as hashes are.
        for name in [
            "http-\(hash(outside)).o", "http-\(stranger).o", "http-\(hash(source).uppercased()).o", "http.o", "",
            "-\(hash(source).dropLast())",
        ] {
            #expect(hashes.replacing(inName: name) == name)
        }
        #expect(PathHashes().replacing(inName: "http-\(hash(source)).o") == "http-\(hash(source)).o")
    }

    @Test("A file that patching renames is listed under its new name")
    func listsRenamedFiles() throws {
        try withScratchFolder { folder in
            var mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB")])
            mapping.hashes = hashes()
            try write("/work/AppA/Sources/net/http.c", to: folder + "/build/http-\(hash(source)).o")
            try write("plain", to: folder + "/build/http-\(stranger).o")
            let listing = TreeListing(root: folder)
            Relocator.patchTree(at: folder, mapping: mapping, tally: Tally(), listing: listing)
            #expect(exists(folder + "/build/http-\(hash(moved(source))).o"))
            expectCurrent(listing, root: folder)
        }
    }

    @Test("Hashes are replaced in bytes, and turned back")
    func replacesInBytes() {
        let hashes = hashes()
        let old = bytes("a-b http-\(hash(source)).o\0http-\(hash(twin)) -\(hash(outside))-")
        let new = bytes("a-b http-\(hash(moved(source))).o\0http-\(hash(moved(twin))) -\(hash(outside))-")

        var value = old
        #expect(hashes.apply(to: &value) == 2)
        #expect(value == new)
        #expect(hashes.apply(to: &value) == 0)
        #expect(hashes.apply(to: &value, reversed: true) == 2)
        #expect(value == old)

        let found = old.withUnsafeBytes { hashes.matches(in: $0).map(\.offset) }
        #expect(found == [8, 48])
        #expect(new.withUnsafeBytes { hashes.matches(in: $0, reversed: true).map(\.offset) } == [8, 48])
        #expect(new.withUnsafeBytes { hashes.matches(in: $0).isEmpty })
    }
}
