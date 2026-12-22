import Testing

@testable import DerivedDataPorter

@Suite("Where a pattern counts")
struct BytePatternTests {
    private func replaced(_ pattern: BytePattern, in input: [UInt8], reversed: Bool = false) -> [UInt8] {
        var result = input
        pattern.apply(to: &result, reversed: reversed)
        return result
    }

    private func replaced(_ pattern: BytePattern, in input: String, reversed: Bool = false) -> String {
        text(replaced(pattern, in: bytes(input), reversed: reversed))
    }

    @Test("Without a context it is replaced wherever it stands, in either direction")
    func anywhere() {
        let pattern = BytePattern(old: bytes("/work/AppA"), new: bytes("/work/AppB"))
        #expect(replaced(pattern, in: "-I/work/AppA/include:/work/AppA") == "-I/work/AppB/include:/work/AppB")
        #expect(replaced(pattern, in: "/work/AppB/include", reversed: true) == "/work/AppA/include")
        #expect(replaced(pattern, in: "/work/AppB/include") == "/work/AppB/include")
    }

    @Test("A short name counts only as the beginning of a MessagePack value")
    func startOfPackedValue() {
        let pattern = BytePattern(old: bytes("AppA."), new: bytes("AppB."), context: .startOfPackedValue)
        // A short string, a longer one and a binary value, each with its length before it.
        #expect(replaced(pattern, in: [0xa9] + bytes("AppA.Tool")) == [0xa9] + bytes("AppB.Tool"))
        let long = String(repeating: "x", count: 35)
        #expect(replaced(pattern, in: [0xd9, 40] + bytes("AppA." + long)) == [0xd9, 40] + bytes("AppB." + long))
        #expect(replaced(pattern, in: [0xc4, 9] + bytes("AppA.Tool")) == [0xc4, 9] + bytes("AppB.Tool"))
        // In text, at the very beginning, and in a value that is shorter than the name.
        #expect(replaced(pattern, in: "x AppA.Tool") == "x AppA.Tool")
        #expect(replaced(pattern, in: "AppA.Tool") == "AppA.Tool")
        #expect(replaced(pattern, in: [0xa3] + bytes("AppA.Tool")) == [0xa3] + bytes("AppA.Tool"))
    }

    @Test("A folder above the checkout counts only where its name ends")
    func wholePath() {
        let pattern = BytePattern(old: bytes("/pool/a"), new: bytes("/pool/b"), context: .wholePath)
        #expect(replaced(pattern, in: "/pool/a") == "/pool/b")
        #expect(replaced(pattern, in: "/pool/a/App/main.c") == "/pool/b/App/main.c")
        #expect(
            replaced(pattern, in: "cd \"/pool/a\" && ls /pool/a; echo /pool/a:/pool/a\n")
                == "cd \"/pool/b\" && ls /pool/b; echo /pool/b:/pool/b\n")
        #expect(replaced(pattern, in: bytes("/pool/a") + [0] + bytes("next")) == bytes("/pool/b") + [0] + bytes("next"))
        // Where the name goes on it is another folder.
        #expect(
            replaced(pattern, in: "/pool/ab /pool/a.old /pool/a-2 /pool/a_")
                == "/pool/ab /pool/a.old /pool/a-2 /pool/a_")
        // A MessagePack value of exactly its length is the folder, whatever value comes next.
        #expect(replaced(pattern, in: [0xa7] + bytes("/pool/a") + [0x61]) == [0xa7] + bytes("/pool/b") + [0x61])
        #expect(replaced(pattern, in: [0xa8] + bytes("/pool/ab")) == [0xa8] + bytes("/pool/ab"))
    }

    @Test(
        "A folder's name ends at what ends a path in text, JSON, a property list or a C string",
        arguments: ["/", "\\", "\"", "'", "<", "\n", "\0", " ", ":", ";", ",", ")"])
    func endOfName(character: String) {
        let pattern = BytePattern(old: bytes("/pool/a"), new: bytes("/pool/b"), context: .wholePath)
        #expect(replaced(pattern, in: "see /pool/a" + character + "x") == "see /pool/b" + character + "x")
    }

    @Test(
        "A folder's name goes on with a letter, a digit, a dot, a dash or an underscore",
        arguments: ["b", "B", "7", ".", "-", "_"])
    func nameGoesOn(character: String) {
        let pattern = BytePattern(old: bytes("/pool/a"), new: bytes("/pool/b"), context: .wholePath)
        #expect(replaced(pattern, in: "see /pool/a" + character + "x") == "see /pool/a" + character + "x")
    }
}

@Suite("A folder beside a moved one")
struct NeighbourPatternTests {
    /// `/work/AppA` moves to `/work/AppB`. Beside the first stands `AppAShared`, beside the
    /// second `AppBShared` and `AppB2`.
    private let pattern = BytePattern(
        old: bytes("/work/AppA"), new: bytes("/work/AppB"),
        siblings: .init(ofOld: [bytes("Shared")], ofNew: [bytes("2"), bytes("Shared")]))

    private func replaced(_ input: [UInt8], reversed: Bool = false) -> [UInt8] {
        var result = input
        pattern.apply(to: &result, reversed: reversed)
        return result
    }

    private func replaced(_ input: String, reversed: Bool = false) -> String {
        text(replaced(bytes(input), reversed: reversed))
    }

    @Test("Its path stays, the moved folder's is replaced")
    func staysInText() {
        #expect(
            replaced("-I/work/AppA/include -I/work/AppAShared/include /work/AppA")
                == "-I/work/AppB/include -I/work/AppAShared/include /work/AppB")
        #expect(replaced("/work/AppAShared") == "/work/AppAShared")
    }

    @Test("Only what is known to stand there is left alone")
    func otherNamesAreReplaced() {
        // In a binary file anything can follow a path, so nothing else is taken for a neighbour.
        #expect(replaced("/work/AppA.build/x /work/AppA-2") == "/work/AppB.build/x /work/AppB-2")
        #expect(replaced("/work/AppAShare") == "/work/AppBShare")
        #expect(replaced(bytes("/work/AppA") + [0xc2, 0x92]) == bytes("/work/AppB") + [0xc2, 0x92])
    }

    @Test("On the way back the neighbours of the new folder count")
    func staysWhenReversed() {
        #expect(replaced("/work/AppB/include", reversed: true) == "/work/AppA/include")
        #expect(
            replaced("/work/AppBShared/include /work/AppB2/x", reversed: true)
                == "/work/AppBShared/include /work/AppB2/x")
        // The neighbour of the old folder is not what is looked for here, and the other way round.
        #expect(replaced("/work/AppAShared/include", reversed: true) == "/work/AppAShared/include")
        #expect(replaced("/work/AppA2/x") == "/work/AppB2/x")
    }

    @Test("A value that announces the folder's own length is the folder, whatever follows")
    func wholeValueIsTheFolder() {
        // The header of a short string, of a longer string and of a binary value, each saying ten bytes.
        for header in [[0xaa], [0xd9, 10], [0xc4, 10]] as [[UInt8]] {
            #expect(
                replaced(header + bytes("/work/AppA") + bytes("Shared")) == header + bytes("/work/AppB")
                    + bytes("Shared"),
                "after the header \(header)")
        }
        // A value of sixteen bytes is the neighbour's path.
        #expect(replaced([0xb0] + bytes("/work/AppAShared")) == [0xb0] + bytes("/work/AppAShared"))
        #expect(
            replaced([0xd9, 24] + bytes("/work/AppAShared/include")) == [0xd9, 24] + bytes("/work/AppAShared/include"))
    }

    @Test("An unshared copy is the same pattern in arrays of its own")
    func unshared() {
        let pattern = BytePattern(
            old: bytes("a/"), new: bytes("b/"), context: .relativePath(after: [bytes("scratch/")], inside: ["/pool/a"]),
            siblings: .init(ofOld: [bytes("Shared")], ofNew: [bytes("Shared")]))
        let copy = pattern.unshared()
        #expect(copy.old == pattern.old && copy.new == pattern.new)
        #expect(copy.context == pattern.context && copy.siblings == pattern.siblings)
        func address(_ array: [UInt8]) -> UnsafePointer<UInt8>? { array.withUnsafeBufferPointer(\.baseAddress) }
        #expect(address(copy.old) != address(pattern.old))
        #expect(address(copy.new) != address(pattern.new))
    }
}
