import Foundation
import Testing

@testable import DerivedDataPorter

/// Writes numbers the way an LLVM bitstream keeps them: the lowest bit first, into the lowest
/// free bit of a byte. It shares no code with what is tested.
struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private(set) var bitCount = 0

    mutating func write(_ value: UInt64, bits: Int) {
        for bit in 0..<bits {
            if bitCount % 8 == 0 { bytes.append(0) }
            if value >> UInt64(bit) & 1 == 1 { bytes[bitCount / 8] |= 1 << UInt8(bitCount % 8) }
            bitCount += 1
        }
    }

    /// An operand of a record without an abbreviation: five bits of the number at a time, each
    /// with a sixth that says whether more follow.
    mutating func writeOperand(_ value: UInt64) {
        var rest = value
        while rest >= 32 {
            write(rest & 0x1f | 0x20, bits: 6)
            rest >>= 5
        }
        write(rest, bits: 6)
    }

    /// A string as a compiler puts it into such a record: its length, then its characters.
    mutating func writeString(_ string: String) {
        writeOperand(UInt64(string.utf8.count))
        writeCharacters(string)
    }

    mutating func writeCharacters(_ string: String) {
        for byte in string.utf8 { writeOperand(UInt64(byte)) }
    }
}

@Suite("Packed strings")
struct PackedStringsTests {
    /// A file with one string in it, whose length begins at any bit of a byte, between bits that are set.
    private func packedFile(_ string: String, leadingBits: Int, then rest: String = "") -> [UInt8] {
        var writer = BitWriter()
        writer.write(UInt64.max, bits: leadingBits)
        // A number that ends before the string, as the operand before it would.
        writer.writeOperand(7)
        writer.writeString(string)
        writer.writeCharacters(rest)
        writer.write(UInt64.max, bits: 13)
        return writer.bytes
    }

    private func patched(_ file: [UInt8], _ patterns: [PackedStrings.Pattern]) throws -> (count: Int, bytes: [UInt8]) {
        try withScratchFolder { folder in
            try write(file, to: folder + "/module.pcm")
            let count = try PackedStrings.patch(fileAt: folder + "/module.pcm", patterns: patterns)
            return (count, try contents(of: folder + "/module.pcm"))
        }
    }

    private let moved = PathMapping.Pair(old: "/work/AppA", new: "/work/AppB")
    private let movedBesideAnother = PathMapping.Pair(
        old: "/work/AppA", new: "/work/AppB", siblings: .init(ofOld: [bytes("Shared")], ofNew: [bytes("Shared")]))
    /// A path of forty bytes: its length takes two groups of six bits instead of one.
    private let long = PathMapping.Pair(
        old: "/work/a-long-folder-name-for-agents/AppA", new: "/work/a-long-folder-name-for-agents/AppB",
        siblings: .init(ofOld: [bytes("Shared")]))

    @Test("Only precompiled modules and headers are searched")
    func mayOccur() {
        #expect(PackedStrings.mayOccur(in: "/b/ModuleCache/Foundation-1X2Y3Z.pcm"))
        #expect(PackedStrings.mayOccur(in: "/b/SharedPrecompiledHeaders/Prefix.pch"))
        #expect(PackedStrings.mayOccur(in: "/b/Prefix.h.gch"))
        #expect(!PackedStrings.mayOccur(in: "/b/main.o"))
        #expect(!PackedStrings.mayOccur(in: "/b/Tool.swiftmodule"))
    }

    @Test("A path gets a pattern for each bit of a byte it can begin at")
    func patterns() {
        let patterns = PackedStrings.patterns(for: [moved])
        #expect(patterns.map(\.shift) == Array(0..<8))
        #expect(patterns.allSatisfy { $0.bitCount == 120 })
        // Ten characters of twelve bits are fifteen bytes; begun inside a byte they touch sixteen.
        #expect(patterns.map(\.old.count) == [15] + [Int](repeating: 16, count: 7))
        #expect(patterns.map { $0.mask[0] } == [0xff, 0xfe, 0xfc, 0xf8, 0xf0, 0xe0, 0xc0, 0x80])
        #expect(patterns.map { $0.mask[$0.mask.count - 1] } == [0xff, 0x01, 0x03, 0x07, 0x0f, 0x1f, 0x3f, 0x7f])
        #expect(patterns.map(\.whole) == [0..<15] + [Range<Int>](repeating: 1..<15, count: 7))
        #expect(patterns.allSatisfy { $0.old.count == $0.new.count && $0.old.count == $0.mask.count })
    }

    @Test("What cannot be replaced in place, or could occur by chance, gets no pattern")
    func noPatterns() {
        #expect(PackedStrings.patterns(for: [.init(old: "/work/A", new: "/work/B")]).isEmpty)
        #expect(PackedStrings.patterns(for: [.init(old: "work/AppA", new: "work/AppB")]).isEmpty)
        #expect(PackedStrings.patterns(for: [.init(old: "/work/AppA", new: "/work/Application")]).isEmpty)
        #expect(PackedStrings.patterns(for: [.init(old: "/work/App\tA", new: "/work/App\tB")]).isEmpty)
    }

    @Test("A path is replaced wherever its first bit falls, and the bits around it stay", arguments: 0..<8)
    func replacesAtEveryBit(leadingBits: Int) throws {
        let file = packedFile("/work/AppA/include", leadingBits: leadingBits)
        let result = try patched(file, PackedStrings.patterns(for: [moved]))
        #expect(result.count == 1)
        #expect(result.bytes == packedFile("/work/AppB/include", leadingBits: leadingBits))
    }

    @Test("A long path is replaced as well", arguments: 0..<8)
    func replacesLongPaths(leadingBits: Int) throws {
        let file = packedFile(long.old + "/include", leadingBits: leadingBits)
        let result = try patched(file, PackedStrings.patterns(for: [long]))
        #expect(result.count == 1)
        #expect(result.bytes == packedFile(long.new + "/include", leadingBits: leadingBits))
    }

    @Test("Every occurrence in a file is replaced, and a file without one is left alone")
    func replacesAll() throws {
        var writer = BitWriter()
        writer.writeString("/work/AppA")
        writer.writeString("-I/work/AppA/include")
        writer.write(5, bits: 3)
        writer.writeString("/work/AppA/Sources/Tool")
        var expected = BitWriter()
        expected.writeString("/work/AppB")
        expected.writeString("-I/work/AppB/include")
        expected.write(5, bits: 3)
        expected.writeString("/work/AppB/Sources/Tool")

        let patterns = PackedStrings.patterns(for: [moved])
        let result = try patched(writer.bytes, patterns)
        #expect(result.count == 3)
        #expect(result.bytes == expected.bytes)

        // What is there as plain bytes is someone else's to replace.
        let plain = bytes("-I/work/AppA/include and nothing packed")
        #expect(try patched(plain, patterns) == (0, plain))
    }

    @Test("The path of a folder beside the moved one stays", arguments: 0..<8)
    func neighbourStays(leadingBits: Int) throws {
        let patterns = PackedStrings.patterns(for: [movedBesideAnother])
        let neighbour = packedFile("/work/AppAShared/include", leadingBits: leadingBits)
        #expect(try patched(neighbour, patterns) == (0, neighbour))

        let own = packedFile("/work/AppA/include", leadingBits: leadingBits)
        #expect(try patched(own, patterns).bytes == packedFile("/work/AppB/include", leadingBits: leadingBits))
        // Without knowing the neighbour its path would move along.
        #expect(try patched(neighbour, PackedStrings.patterns(for: [moved])).count == 1)
    }

    @Test("A string of exactly the folder's length is the folder, whatever follows it", arguments: 0..<8)
    func wholeStringIsTheFolder(leadingBits: Int) throws {
        // Ten characters announced, and the next operands happen to spell the neighbour's ending.
        let short = packedFile("/work/AppA", leadingBits: leadingBits, then: "Shared")
        #expect(
            try patched(short, PackedStrings.patterns(for: [movedBesideAnother])).bytes
                == packedFile("/work/AppB", leadingBits: leadingBits, then: "Shared"))

        let longer = packedFile(long.old, leadingBits: leadingBits, then: "Shared")
        #expect(
            try patched(longer, PackedStrings.patterns(for: [long])).bytes
                == packedFile(long.new, leadingBits: leadingBits, then: "Shared"))
        let neighbour = packedFile(long.old + "Shared/include", leadingBits: leadingBits)
        #expect(try patched(neighbour, PackedStrings.patterns(for: [long])) == (0, neighbour))
    }

    @Test("The end of a longer length is not taken for the folder's length")
    func lengthThatOnlyEndsLikeTheFolders() throws {
        // 330 is written as two groups of six bits, and the second one is 10: the length of the
        // folder's path. The string is the neighbour's all the same.
        let padding = String(repeating: "x", count: 330 - "/work/AppAShared/".utf8.count)
        let neighbour = packedFile("/work/AppAShared/" + padding, leadingBits: 3)
        #expect(try patched(neighbour, PackedStrings.patterns(for: [movedBesideAnother])) == (0, neighbour))

        // 1280 ends with the two groups that 40 is written as.
        let longPadding = String(repeating: "x", count: 1280 - (long.old + "Shared/").utf8.count)
        let longNeighbour = packedFile(long.old + "Shared/" + longPadding, leadingBits: 5)
        #expect(try patched(longNeighbour, PackedStrings.patterns(for: [long])) == (0, longNeighbour))
    }

    @Test("A path inside a longer one that moves is part of that one")
    func longestPathWins() throws {
        let pairs = [moved, PathMapping.Pair(old: "/work/AppA-build", new: "/work/AppB-store")]
        let patterns = PackedStrings.patterns(for: pairs)
        #expect(patterns.map(\.bitCount) == [Int](repeating: 192, count: 8) + [Int](repeating: 120, count: 8))

        var writer = BitWriter()
        writer.writeString("/work/AppA-build/x")
        writer.writeString("/work/AppA/x")
        var expected = BitWriter()
        expected.writeString("/work/AppB-store/x")
        expected.writeString("/work/AppB/x")
        let result = try patched(writer.bytes, patterns)
        #expect(result.count == 2)
        #expect(result.bytes == expected.bytes)
    }

    @Test("A search finds a path and what is below it, not the neighbour, and changes nothing")
    func finding() throws {
        try withScratchFolder { folder in
            var writer = BitWriter()
            writer.write(1, bits: 2)
            writer.writeString("/work/AppA/include")
            writer.writeString("/work/AppAShared/include")
            writer.writeString("/work/AppA")
            try write(writer.bytes, to: folder + "/header.pch")

            let patterns = PackedStrings.patterns(finding: [movedBesideAnother])
            let found = try PackedStrings.matches(of: patterns, inFileAt: folder + "/header.pch")
            // The first path begins at bit 8: two bits and the six of its length come before it.
            // The neighbour's follows at bit 230 and the folder itself at bit 524.
            #expect(found.map(\.offset) == [1, 65])
            #expect(found.map(\.pattern.shift) == [0, 4])
            #expect(try PackedStrings.patch(fileAt: folder + "/header.pch", patterns: patterns) == 2)
            #expect(try contents(of: folder + "/header.pch") == writer.bytes)

            try write([UInt8](), to: folder + "/empty.pch")
            #expect(try PackedStrings.matches(of: patterns, inFileAt: folder + "/empty.pch").isEmpty)
        }
    }

    @Test("A patched file keeps its inode, permissions and times")
    func keepsTheFile() throws {
        try withScratchFolder { folder in
            let file = folder + "/module.pcm"
            try write(packedFile("/work/AppA/include", leadingBits: 4), to: file)
            #expect(chmod(file, 0o444) == 0)
            try setModificationTime(of: file, seconds: 1_700_000_000)
            let before = try FileState(file)

            #expect(try PackedStrings.patch(fileAt: file, patterns: PackedStrings.patterns(for: [moved])) == 1)
            #expect(try FileState(file) == before)
            #expect(try contents(of: file) == packedFile("/work/AppB/include", leadingBits: 4))
        }
    }
}

@Suite("Packed strings in a real precompiled header", .enabled(if: Toolchain.isAvailable))
struct PrecompiledHeaderTests {
    /// Where `path` occurs in `file` in packed form, at any bit: found with the writer of the
    /// tests, not with the patterns that are tested.
    private func packedOccurrences(of path: String, in file: [UInt8]) -> Int {
        var count = 0
        for shift in 0..<8 {
            var writer = BitWriter()
            writer.write(0, bits: shift)
            writer.writeCharacters(path)
            let needle = writer.bytes
            // The first and the last byte share their other bits with what stands around the path.
            var mask = [UInt8](repeating: 0xff, count: needle.count)
            mask[0] = 0xff << UInt8(shift)
            let used = (shift + 12 * path.utf8.count) % 8
            if used != 0 { mask[mask.count - 1] = 0xff >> UInt8(8 - used) }
            let last = needle.count - 1
            let whole = Array(needle[1..<last])
            file.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var position = 0
                while position + whole.count <= buffer.count,
                    let hit = memmem(base + position, buffer.count - position, whole, whole.count)
                {
                    let start = base.distance(to: hit) - 1
                    position = start + 2
                    guard start >= 0, start + last < buffer.count else { continue }
                    if buffer[start] & mask[0] == needle[0], buffer[start + last] & mask[last] == needle[last] {
                        count += 1
                    }
                }
            }
        }
        return count
    }

    @Test("The compiler's own options are replaced in it, and the compiler takes it at the new place")
    func relocatesAHeader() throws {
        try withScratchFolder { root in
            let old = root + "/AppA"
            let new = root + "/AppB"
            let neighbour = root + "/AppAShared"
            for folder in [old, new, neighbour] {
                try write("#define VALUE 42\n", to: folder + "/include/value.h")
                try setModificationTime(of: folder + "/include/value.h", seconds: 1_700_000_000)
            }
            for folder in [old, new] {
                try write(
                    "#include \"value.h\"\nstatic inline int value(void) { return VALUE; }\n", to: folder + "/Prefix.h")
                try setModificationTime(of: folder + "/Prefix.h", seconds: 1_700_000_000)
                try write("int main(void) { return value() == 42 ? 0 : 1; }\n", to: folder + "/main.c")
            }
            func options(_ checkout: String) -> [String] {
                ["-I" + checkout + "/include", "-I" + neighbour + "/include", "-working-directory", checkout]
            }
            let header = root + "/build/Prefix.pch"
            try makeFolder(root + "/build")
            try Toolchain.clang(["-x", "c-header", old + "/Prefix.h", "-o", header] + options(old))

            let original = try contents(of: header)
            // The compiler lists what it was told to search as it reads it from the header.
            let searched = "    User entries:\n      " + old + "/include\n      " + neighbour + "/include\n"
            try #require(try Toolchain.information(inPrecompiled: header).contains(searched))
            let packedBefore = packedOccurrences(of: old, in: original)
            let neighboursBefore = packedOccurrences(of: neighbour, in: original)
            // The working directory, the search path, and the neighbour's search path, which begins alike.
            try #require(packedBefore >= 3)
            try #require(neighboursBefore >= 1)

            let pairs = PathMapping.folderPairs([(old, new)])
            #expect(pairs[0].siblings.ofOld.map(text) == ["Shared"])
            let mapping = try PathMapping(pairs: pairs)
            let plain = try FilePatcher.patch(fileAt: header, patterns: mapping.bytePatterns)
            let packed = try PackedStrings.patch(fileAt: header, patterns: PackedStrings.patterns(for: pairs))
            #expect(plain >= 1)
            #expect(packed == packedBefore - neighboursBefore)

            let relocated = try contents(of: header)
            #expect(relocated.count == original.count)
            #expect(packedOccurrences(of: neighbour, in: relocated) == neighboursBefore)
            #expect(packedOccurrences(of: old, in: relocated) == neighboursBefore)
            #expect(packedOccurrences(of: new, in: relocated) == packedBefore - neighboursBefore)
            #expect(!relocated.contains(bytes(old + "/")))
            #expect(BuildFolder.files(in: root + "/build", mentioning: [old]).isEmpty)
            #expect(BuildFolder.files(in: root + "/build", mentioning: [neighbour]) == [header])

            // With the old checkout gone, the compiler takes the header at the new place as it is,
            // without a warning. As it was written it is of no use there: it names files that
            // are not there any more.
            try FileManager.default.removeItem(atPath: old)
            func use(_ header: String) -> [String] {
                ["-fsyntax-only", "-Werror", "-Winvalid-pch", "-include-pch", header, new + "/main.c"] + options(new)
            }
            try Toolchain.clang(use(header))
            try write(original, to: root + "/build/Original.pch")
            #expect(try !Toolchain.clangAccepts(use(root + "/build/Original.pch")))

            // The compiler reads every path of the checkout as the new one, also those it packed,
            // and the neighbour's as it was.
            let information = try Toolchain.information(inPrecompiled: header)
            #expect(
                information.contains("    User entries:\n      " + new + "/include\n      " + neighbour + "/include\n"))
            #expect(information.contains("  Input file: " + new + "/Prefix.h\n"))
            #expect(information.contains("  Input file: " + new + "/include/value.h\n"))
            #expect(!information.contains(old + "/"))
            // With the paths replaced only where they are plain bytes, the packed ones are the old ones still.
            try write(original, to: root + "/build/Plain.pch")
            #expect(try FilePatcher.patch(fileAt: root + "/build/Plain.pch", patterns: mapping.bytePatterns) == plain)
            let half = try Toolchain.information(inPrecompiled: root + "/build/Plain.pch")
            #expect(half.contains("  Input file: " + new + "/Prefix.h\n"))
            #expect(half.contains(searched))
        }
    }
}
