import Testing

@testable import DerivedDataPorter

@Suite("Bytes")
struct BytesTests {
    @Test("A run of bytes is found, an empty one is not")
    func contains() {
        #expect(bytes("abcdef").contains(bytes("cde")))
        #expect(bytes("abcdef").contains(bytes("abcdef")))
        #expect(!bytes("abcdef").contains(bytes("ce")))
        #expect(!bytes("ab").contains(bytes("abc")))
        #expect(!bytes("abc").contains([UInt8]()))
    }

    @Test("Every occurrence is replaced by an equally long one")
    func replacesInPlace() {
        var value = bytes("/a/x /a/y /b/z /a/")
        #expect(value.replaceOccurrences(of: bytes("/a/"), with: bytes("/c/")) == 3)
        #expect(text(value) == "/c/x /c/y /b/z /c/")

        var untouched = bytes("/b/z")
        #expect(untouched.replaceOccurrences(of: bytes("/a/"), with: bytes("/c/")) == 0)
        #expect(text(untouched) == "/b/z")
    }

    @Test("An occurrence does not begin inside the one before it")
    func doesNotOverlap() {
        var value = bytes("aaaaa")
        #expect(value.replaceOccurrences(of: bytes("aa"), with: bytes("bb")) == 2)
        #expect(text(value) == "bbbba")
    }

    @Test("An occurrence that is not approved stays, and the search goes on behind it")
    func asksBeforeReplacing() {
        var value = bytes("aXaYaZ")
        let replaced = value.replaceOccurrences(of: bytes("a"), with: bytes("b")) { buffer, offset in
            buffer[offset + 1] != UInt8(ascii: "Y")
        }
        #expect(replaced == 2)
        #expect(text(value) == "bXaYbZ")
    }

    @Test("A replacement of another length moves what follows")
    func replacesResizing() {
        var longer = bytes("one two one")
        #expect(longer.replaceOccurrences(of: bytes("one"), resizingWith: bytes("three")) == 2)
        #expect(text(longer) == "three two three")

        var shorter = bytes("one two one")
        #expect(shorter.replaceOccurrences(of: bytes("one"), resizingWith: [UInt8]()) == 2)
        #expect(text(shorter) == " two ")

        var untouched = bytes("two")
        #expect(untouched.replaceOccurrences(of: bytes("one"), resizingWith: bytes("three")) == 0)
        #expect(text(untouched) == "two")

        var choosy = bytes("a1 a2 a3")
        let replaced = choosy.replaceOccurrences(of: bytes("a"), resizingWith: bytes("bb")) { buffer, offset in
            buffer[offset + 1] != UInt8(ascii: "2")
        }
        #expect(replaced == 2)
        #expect(text(choosy) == "bb1 a2 bb3")
    }

    @Test("Four bytes are read as a number in either order, and not past the end")
    func readsNumbers() {
        let value: [UInt8] = [0x00, 0x12, 0x34, 0x56, 0x78]
        #expect(value.bigEndian(at: 1) == 0x1234_5678)
        #expect(value.littleEndian(at: 1) == 0x7856_3412)
        #expect(value.bigEndian(at: 2) == nil)
        #expect(value.littleEndian(at: -1) == nil)
    }

    @Test("MD5 is written in lowercase hex")
    func md5() {
        // The test suite of RFC 1321.
        #expect(text(md5Hex([])) == "d41d8cd98f00b204e9800998ecf8427e")
        #expect(text(md5Hex(bytes("abc"))) == "900150983cd24fb0d6963f7d28e17f72")
        #expect(text(md5Hex(bytes("message digest"))) == "f96b697d7cb7938d525a2f31aaf161d0")
    }

    @Test("A number in LEB128 is read up to its last byte")
    func readsLEB() {
        // The example of the DWARF specification.
        let value: [UInt8] = [0xe5, 0x8e, 0x26, 0x7f]
        var position = 0
        #expect(value.unsignedLEB(at: &position, before: value.count) == 624_485)
        #expect(position == 3)
        #expect(value.unsignedLEB(at: &position, before: value.count) == 127)
        #expect(position == 4)

        var cut = 0
        #expect(value.unsignedLEB(at: &cut, before: 2) == nil)
        var behind = 4
        #expect(value.unsignedLEB(at: &behind, before: value.count) == nil)
    }

    @Test("The hash of the name tables is Bernstein's")
    func hashesNames() {
        #expect(DebugNames.hash(bytes("")) == 5381)
        #expect(DebugNames.hash(bytes("a")) == 177_670)
        #expect(DebugNames.hash(bytes("main")) == 2_090_499_946)
        #expect(DebugNames.hash(bytes("Cleanup<(lambda at /work/AppA/Sources/file.cc:25:37)>")) == 2_060_898_476)
    }
}
