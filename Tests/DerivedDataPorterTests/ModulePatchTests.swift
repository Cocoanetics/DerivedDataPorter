import Foundation
import Testing

@testable import DerivedDataPorter

/// Writes an LLVM bitstream, as far as the tests need one.
private struct BitstreamWriter {
    private var bits: [Bool] = []
    private var open: [(lengthAt: Int, outerWidth: Int)] = []
    private var width = 2

    init(signature: [UInt8]) {
        for byte in signature { fixed(Int(byte), 8) }
    }

    /// The bit that is written next.
    var position: Int { bits.count }

    var contents: [UInt8] {
        stride(from: 0, to: bits.count, by: 8).map { start in
            (0..<8).reduce(0) { $0 | (bits[start + $1] ? 1 << $1 : 0) }
        }
    }

    mutating func fixed(_ value: Int, _ width: Int) {
        for bit in 0..<width { bits.append(value >> bit & 1 == 1) }
    }

    mutating func variable(_ value: Int, _ width: Int) {
        var rest = value
        let more = 1 << (width - 1)
        while rest >= more {
            fixed(rest & (more - 1) | more, width)
            rest >>= width - 1
        }
        fixed(rest, width)
    }

    private mutating func align() { while bits.count % 32 != 0 { bits.append(false) } }

    mutating func block(_ id: Int, _ body: (inout Self) -> Void) {
        fixed(1, width)
        variable(id, 8)
        variable(5, 4)
        align()
        open.append((bits.count, width))
        fixed(0, 32)
        width = 5
        body(&self)
        fixed(0, width)
        align()
        guard let (lengthAt, outerWidth) = open.popLast() else { return }
        let words = (bits.count - lengthAt - 32) / 32
        for bit in 0..<32 { bits[lengthAt + bit] = words >> bit & 1 == 1 }
        width = outerWidth
    }

    mutating func record(_ code: Int, _ values: [Int]) {
        fixed(3, width)
        variable(code, 6)
        variable(values.count, 6)
        for value in values { variable(value, 6) }
    }

    /// Defines the next abbreviation of the block: a code, numbers of 16 bits in pieces, and at the
    /// end a list of numbers of 32 bits or a blob.
    mutating func abbreviation(code: Int, numbers: Int, endsWithBlob: Bool) {
        fixed(2, width)
        variable(1 + numbers + (endsWithBlob ? 1 : 2), 5)
        fixed(1, 1)
        variable(code, 8)
        for _ in 0..<numbers {
            fixed(0, 1)
            fixed(2, 3)
            variable(16, 5)
        }
        fixed(0, 1)
        fixed(endsWithBlob ? 5 : 3, 3)
        guard !endsWithBlob else { return }
        fixed(0, 1)
        fixed(1, 3)
        variable(32, 5)
    }

    mutating func blob(_ abbreviation: Int, _ contents: [UInt8], after numbers: [Int] = []) {
        fixed(abbreviation, width)
        for number in numbers { variable(number, 16) }
        variable(contents.count, 6)
        align()
        for byte in contents { fixed(Int(byte), 8) }
        align()
    }

    mutating func list(_ abbreviation: Int, _ numbers: [Int]) {
        fixed(abbreviation, width)
        variable(numbers.count, 6)
        for number in numbers { fixed(number, 32) }
    }
}

@Suite("Names of precompiled modules in Swift modules")
struct ModulePatchTests {
    private static let folder = "/scratch/App-1/out/SDKExplicitPrecompiledModules/"

    /// The declarations of a module, each a number at a place that the index names.
    private static let declarations = [0x1234_5678, 0x0bad_cafe, 0x7eee_eeee]

    /// A module built against `Foundation` and `zlib` with file names that have these hashes.
    private func module(
        foundation: String, zlib: String, version: [Int] = [0, 1003], indexRecord: Int? = nil,
        note: String = "nothing", tableStart: Int? = nil
    ) -> [UInt8] {
        var writer = BitstreamWriter(signature: [0xe2, 0x9c, 0xa8, 0x0e])
        let files = [("Foundation", "Foundation-\(foundation).pcm"), ("zlib", "zlib-\(zlib).pcm")]
        writer.block(8) { writer in
            writer.block(9) { writer in
                writer.record(1, version + [5, 5])
                writer.abbreviation(code: 4, numbers: 0, endsWithBlob: true)
                writer.blob(4, bytes(note))
                writer.block(16) { writer in
                    writer.abbreviation(code: 2, numbers: 0, endsWithBlob: true)
                    writer.blob(4, bytes("-DDEBUG=1"))
                    for (name, file) in files { writer.blob(4, bytes("-fmodule-file=\(name)=\(Self.folder)\(file)")) }
                }
            }
            writer.block(10) { writer in
                writer.abbreviation(code: 11, numbers: 2, endsWithBlob: true)
                for (name, file) in files {
                    writer.blob(4, bytes("\(name)\0\(file)\0\0\0\(name).modulemap\0"), after: [26, 27])
                }
            }
            var places: [Int] = []
            writer.block(11) { writer in
                for declaration in Self.declarations {
                    // Not at a byte: a record begins wherever the one before it ended.
                    writer.fixed(0, 3)
                    places.append(writer.position)
                    writer.fixed(declaration, 32)
                }
            }
            writer.block(13) { writer in
                writer.abbreviation(code: 2, numbers: 0, endsWithBlob: false)
                writer.abbreviation(code: 4, numbers: 1, endsWithBlob: true)
                writer.abbreviation(code: 23, numbers: 1, endsWithBlob: true)
                writer.list(4, places + [0])
                writer.blob(5, bytes("identifiers of declarations"), after: [0])
                let table = self.table(from: ["load", "description"], to: Array(places.prefix(2)))
                writer.blob(6, table.contents, after: [tableStart ?? table.start])
                if let indexRecord { writer.record(indexRecord, [1]) }
            }
        }
        return writer.contents
    }

    /// LLVM's on-disk hash table with an empty bucket and one that has all entries.
    private func table(from names: [String], to places: [Int]) -> (contents: [UInt8], start: Int) {
        func number(_ value: Int, _ count: Int) -> [UInt8] {
            (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }
        var contents: [UInt8] = [0, 0, 0, 0] + number(names.count, 2)
        for (name, place) in zip(names, places) {
            contents += number(0x5a5a_5a5a, 4) + number(name.utf8.count, 2) + bytes(name) + number(place, 4)
        }
        contents += [UInt8](repeating: 0, count: -contents.count & 3)
        return (contents + number(2, 4) + number(names.count, 4) + number(0, 4) + number(4, 4), contents.count)
    }

    private func paths(from old: (String, String), to new: (String, String)) -> [(old: String, new: String)] {
        [("Foundation", old.0, new.0), ("zlib", old.1, new.1)].map { name, old, new in
            ("\(Self.folder)\(name)-\(old).pcm", "\(Self.folder)\(name)-\(new).pcm")
        }
    }

    // In base 36 a hash has 24 or 25 characters, now and then fewer. The names of `zlib` are chosen
    // so that a blob takes one word more or less with a character more or less.
    @Test(
        "A module with other names is the one the compiler would have written with them",
        arguments: [
            ("4JO59F3TH5NLH3J2ZVKI6GRCC", "EEBX5XQ4XIT8QNZU8LPDTUBBN"), ("4JO59F3TH5NLH3J2ZVKI6GRCC", "0"),
            ("QY6CAJRYE2QDMDIEOYCVB0X7", "EEBX5XQ4XIT8QNZU8LPDTUBBN"),
            ("UJ7ZCJ923ZOQNN8WICEO41", "8HBLU29P13VSQLTK2PC57X0XJ"),
        ])
    func renames(foundation: String, zlib: String) throws {
        let old = ("5W5ENJIKWM90HOYAGFTI9B1QU", "69LYW6092IB2GVVG4LNBLPXK1")
        let before = module(foundation: old.0, zlib: old.1)
        let expected = module(foundation: foundation, zlib: zlib)
        let forward = paths(from: old, to: (foundation, zlib)), back = paths(from: (foundation, zlib), to: old)
        #expect(try #require(ModulePatch(before)).module(naming: forward) == expected)
        #expect(try #require(ModulePatch(expected)).module(naming: back) == before)
        #expect(try #require(ModulePatch(before)).module(naming: paths(from: old, to: old)) == before)

        var places: [UInt64] = []
        try expected.withUnsafeBytes { bytes in
            var reader = BitstreamReader(bytes, start: 4)
            try reader.walk(entering: [8, 13]) { record in
                guard let list = record.list else { return true }
                for index in 0..<list.count {
                    places.append(
                        try #require(BitstreamReader.number(at: list.start + 32 * index, width: 32, in: bytes)))
                }
                return true
            }
            let found = places.dropLast().map { BitstreamReader.number(at: Int($0), width: 32, in: bytes) }
            #expect(found == Self.declarations.map { UInt64($0) })
        }
        // A declaration that is nowhere stays that.
        #expect(places.last == 0)
    }

    @Test("What is not known for certain is left to the compiler")
    func refuses() throws {
        #expect(ModulePatch(module(foundation: "1", zlib: "2")) != nil)
        #expect(ModulePatch(module(foundation: "1", zlib: "2", version: [0, 1004])) == nil)
        #expect(ModulePatch(module(foundation: "1", zlib: "2", indexRecord: 30)) == nil)
        #expect(ModulePatch(module(foundation: "1", zlib: "2", note: "zlib-2.pcm")) == nil)
        #expect(ModulePatch(bytes("no module")) == nil)
        #expect(ModulePatch([]) == nil)
    }

    @Test("A module cut short is not patched, and neither reads past its end")
    func refusesDamaged() {
        let whole = module(foundation: "1", zlib: "2")
        for length in stride(from: 0, to: whole.count, by: 4) { #expect(ModulePatch(Array(whole[..<length])) == nil) }
    }

    @Test("A module whose table begins past its end is not patched", arguments: [1 << 20, Int.max - 4, Int.max])
    func refusesTableOutside(start: Int) {
        #expect(ModulePatch(module(foundation: "1", zlib: "2", tableStart: start)) == nil)
    }

    @Test("A module that names one no map has, or one with two new names, is not patched")
    func needsEveryName() throws {
        let patch = try #require(ModulePatch(module(foundation: "1", zlib: "2")))
        let known = paths(from: ("1", "2"), to: ("3", "4"))
        #expect(patch.module(naming: known) != nil)
        #expect(patch.module(naming: Array(known.prefix(1))) == nil)
        #expect(patch.module(naming: known + [("/elsewhere/zlib-2.pcm", "/elsewhere/zlib-5.pcm")]) == nil)
    }
}

@Suite("What precompiled modules were built against")
struct ModuleImportsTests {
    /// Writes a precompiled module that imports others, each with a size.
    private func write(
        _ imports: [(name: String, size: Int)], version: Int = 34, nameLength: Int? = nil, to path: String
    ) throws {
        var writer = BitstreamWriter(signature: bytes("CPCH"))
        writer.block(15) { writer in
            writer.record(1, [version, 0, 21, 0])
            writer.abbreviation(code: 2, numbers: 8, endsWithBlob: true)
            for (name, size) in imports {
                let file = bytes("/out/" + name + ".pcm")
                writer.blob(
                    4, bytes(name) + [UInt8](repeating: 0, count: 20) + file,
                    after: [5, 178_078, nameLength ?? name.utf8.count, 0, size, 0, 0, file.count])
            }
        }
        try DerivedDataPorterTests.write(writer.contents, to: path)
    }

    @Test("Modules match while each has the size its importers recorded")
    func matches() throws {
        try withScratchFolder { root in
            let (upper, lower) = (root + "/Upper-1.pcm", root + "/Lower-1.pcm")
            try write([], to: lower)
            let size = Int(try FileState(lower).size)
            try write([("Lower", size)], to: upper)
            func imports() -> [String: ModuleImports] {
                [upper, lower].reduce(into: [:]) { $0[$1] = ModuleImports(ofModuleAt: $1) }
            }
            #expect(imports()[upper]?.sizes == ["Lower": size])
            #expect(ModuleImports.match(["Upper": upper, "Lower": lower], imports: imports()))
            // The map has to have what its modules import.
            #expect(!ModuleImports.match(["Upper": upper], imports: imports()))

            try DerivedDataPorterTests.write(try contents(of: lower) + [0, 0, 0, 0], to: lower)
            #expect(!ModuleImports.match(["Upper": upper, "Lower": lower], imports: imports()))
        }
    }

    @Test("A module that states a longer name than it has says nothing", arguments: [1 << 20, Int.max - 20, Int.max])
    func needsWholeName(length: Int) throws {
        try withScratchFolder { root in
            try write([("Lower", 8)], nameLength: length, to: root + "/Upper.pcm")
            #expect(ModuleImports(ofModuleAt: root + "/Upper.pcm") == nil)
        }
    }

    @Test("A module of another version of the compiler, or no module, says nothing")
    func needsKnownVersion() throws {
        try withScratchFolder { root in
            try write([("Lower", 8)], version: 35, to: root + "/Upper.pcm")
            #expect(ModuleImports(ofModuleAt: root + "/Upper.pcm") == nil)
            try DerivedDataPorterTests.write("text", to: root + "/text.pcm")
            #expect(ModuleImports(ofModuleAt: root + "/text.pcm") == nil)
            #expect(ModuleImports(ofModuleAt: root + "/missing.pcm") == nil)
        }
    }
}
