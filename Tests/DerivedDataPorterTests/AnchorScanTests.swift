import Testing

@testable import DerivedDataPorter

@Suite("Searching for many patterns in one pass")
struct AnchorScanTests {
    private let source = "/work/AppA/Sources/net/http.c"

    private func hashes() -> PathHashes {
        let hash = text(md5Hex(bytes(source)))
        return PathHashes(nodes: [bytes(source), bytes("/work/AppA/build/http-\(hash).o")]) {
            $0.replacingOccurrences(of: "/work/AppA", with: "/work/AppB")
        }
    }

    private func patterns() throws -> [BytePattern] {
        // The last one overlaps itself: a search for it goes on behind each match.
        try PathMapping(pairs: [
            .init(old: "/work/AppA", new: "/work/AppB"),
            .init(old: "/work/AppA-build", new: "/work/AppB-build"),
            .init(old: "/tmp/AppA", new: "/tmp/AppB"),
        ]).patterns + [BytePattern(old: bytes("/x/x/"), new: bytes("/y/y/"))]
    }

    /// Text made of the pieces the patterns are made of, and of pieces that only begin like them.
    private func sample(_ generator: inout some RandomNumberGenerator, length: Int) -> [UInt8] {
        let hash = text(md5Hex(bytes(source)))
        let pieces = [
            "/work/AppA", "/work/AppA-build/", "/work/AppA/x", #"\/work\/AppA"#, "/tmp/AppA", "/work/App", "/w", "/x",
            "/",
            "\\", "-", "-\(hash)", "-\(hash.prefix(20))", "-0", "AppA", "\0", " ", "\"", "x",
        ].map(bytes)
        var result: [UInt8] = []
        while result.count < length { result += pieces.randomElement(using: &generator)! }
        return Array(result.prefix(length))
    }

    @Test("One pass finds what a pass for each pattern finds, in every block position")
    func agreesWithOnePassPerPattern() throws {
        let patterns = try patterns()
        let hashes = hashes()
        try #require(hashes.count == 1)
        var generator = SplitMix(seed: 1619)
        for length in Array(0...70) + [255, 4096, 65_537] {
            for _ in 0..<20 {
                let data = sample(&generator, length: length)
                data.withUnsafeBytes { bytes in
                    let single = FilePatcher.matches(of: patterns, hashes: hashes, in: bytes)
                    let reference = FilePatcher.matchesOneByOne(of: patterns, hashes: hashes, in: bytes)
                    #expect(single.map(\.offset) == reference.map(\.offset), "\(text(data))")
                    #expect(single.map(\.pattern.old) == reference.map(\.pattern.old), "\(text(data))")

                    let needles = FilePatcher.searchPrefixes(of: patterns)
                    let anywhere = !needles.allSatisfy { !data.contains($0) } || !hashes.matches(in: bytes).isEmpty
                    #expect(FilePatcher.mayContain(needles, hashes: hashes, in: bytes) == anywhere, "\(text(data))")
                }
            }
        }
    }

    @Test("Looking only at recorded places finds what a pass through everything finds")
    func recordedCandidates() throws {
        let indexed = try patterns()
        let hashes = hashes()
        // A relocation may look for fewer patterns than the index recorded, sharing shorter beginnings.
        let subsets = [indexed, indexed.filter { !$0.old.starts(with: bytes("/tmp")) }, Array(indexed.suffix(2))]
        var generator = SplitMix(seed: 2112)
        for length in Array(0...70) + [255, 4096, 65_537] {
            for _ in 0..<10 {
                let data = sample(&generator, length: length)
                data.withUnsafeBytes { bytes in
                    let candidates = FilePatcher.candidates(
                        of: FilePatcher.searchPrefixes(of: indexed), hashes: hashes, in: bytes)
                    for patterns in subsets {
                        let full = FilePatcher.matches(of: patterns, hashes: hashes, in: bytes)
                        let replayed = FilePatcher.matches(of: patterns, hashes: hashes, in: bytes, at: candidates)
                        #expect(replayed.map(\.offset) == full.map(\.offset), "\(text(data))")
                        #expect(replayed.map(\.pattern.old) == full.map(\.pattern.old), "\(text(data))")
                        let near = FilePatcher.contains(patterns, near: candidates, reach: 1, in: bytes)
                        let anywhere = !FilePatcher.matches(of: patterns, hashes: PathHashes(), in: bytes).isEmpty
                        #expect(near == anywhere, "\(text(data))")
                    }
                }
            }
        }
    }

    @Test("A pattern that a replacement near a recorded place forms is found")
    func formedNearCandidates() {
        let pattern = BytePattern(old: bytes("/work/AppA"), new: bytes("/work/AppA"))
        // `AppA` was written at offset 12 over what was recorded there; `/work/AppA` begins six bytes before.
        let data = bytes("xxxxxx/work/AppA/yyyyyyyyyyyyyyyyyyyyyyyyyyy")
        data.withUnsafeBytes { bytes in
            #expect(FilePatcher.contains([pattern], near: [12], reach: 4, in: bytes))
            #expect(!FilePatcher.contains([pattern], near: [30], reach: 4, in: bytes))
            #expect(!FilePatcher.contains([pattern], near: [], reach: 4, in: bytes))
        }
    }

    @Test("Only the ranges of data are looked at, unless a string begins with a zero")
    func scansDataOnly() {
        let data = bytes("/work/AppA ") + [UInt8](repeating: 0, count: 20) + bytes("/work/AppA /work/AppA")
        let starts = [0, 31, 42]
        let ranges = [0..<4, 31..<32]
        data.withUnsafeBytes { buffer in
            func offsets(_ needles: [[UInt8]], within ranges: [Range<Int>]?) -> [Int] {
                var found: [Int] = []
                AnchorScan(needles: needles, hashes: false)?.forEachCandidate(in: buffer, within: ranges) {
                    found.append($0)
                    return true
                }
                return found
            }
            #expect(offsets([bytes("/w")], within: nil) == starts)
            // A string that begins at the last byte of a range is still seen whole.
            #expect(offsets([bytes("/w")], within: ranges) == [0, 31])
            #expect(offsets([bytes("/w"), [0, 0]], within: ranges).filter { data[$0] != 0 } == starts)
            let found = FilePatcher.matches(
                of: [BytePattern(old: bytes("/work/AppA"), new: bytes("/work/AppB"))],
                hashes: PathHashes(), in: buffer, within: ranges)
            #expect(found.map(\.offset) == [0, 31])
        }
    }

    @Test("A pattern at the very end, and one too short for a pair of bytes, are found")
    func edges() {
        let short = [BytePattern(old: bytes("/"), new: bytes("_"))]
        let long = [BytePattern(old: bytes("/work/AppA"), new: bytes("/work/AppB"))]
        for prefix in 0..<40 {
            let data = bytes(String(repeating: "x", count: prefix) + "/work/AppA")
            data.withUnsafeBytes { bytes in
                #expect(FilePatcher.matches(of: long, hashes: PathHashes(), in: bytes).map(\.offset) == [prefix])
                #expect(
                    FilePatcher.matches(of: short, hashes: PathHashes(), in: bytes).map(\.offset) == [
                        prefix, prefix + 5,
                    ])
            }
        }
        #expect(AnchorScan(needles: [bytes("/")], hashes: false) == nil)
        #expect(AnchorScan(needles: [], hashes: false) != nil)
    }
}

/// Numbers that are the same in every run.
private struct SplitMix: RandomNumberGenerator {
    var seed: UInt64

    mutating func next() -> UInt64 {
        seed &+= 0x9E37_79B9_7F4A_7C15
        var value = seed
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
