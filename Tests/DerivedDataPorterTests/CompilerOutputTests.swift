import Foundation
import Testing

@testable import DerivedDataPorter

/// What compilers derive from paths in the files they write, checked on files they wrote here:
/// what is built in the old checkout and relocated has to be what they build in the new one.
@Suite("Files the compiler writes", .enabled(if: Toolchain.isAvailable))
struct CompilerOutputTests {
    /// C++ names a lambda after the place it is written at, and a type made from it after the
    /// lambda. What is declared in a namespace names the namespace as what encloses it.
    private let lambdas = """
        template <typename F> struct Cleanup {
            F action;
            ~Cleanup() { action(); }
        };
        template <typename F> Cleanup<F> cleanup(F action) { return Cleanup<F>{action}; }

        namespace tool {
        struct Counter {
            int value = 0;
        };
        int count(int limit) {
            Counter counter;
            for (int index = 0; index < limit; index += 1) {
                auto once = cleanup([&] { counter.value += 1; });
                auto twice = cleanup([&] { counter.value += 2; });
                auto thrice = cleanup([&] { counter.value += 3; });
            }
            return counter.value;
        }
        }

        namespace shapes {
        namespace flat {
        struct Point {
            long x = 0;
            long y = 0;
        };
        long sum(Point point) { return point.x + point.y; }
        }
        enum class Colour { red, green };
        long area(flat::Point point, Colour colour) {
            auto reset = cleanup([&] { point.x = 0; });
            return colour == Colour::red ? point.x * point.y : flat::sum(point);
        }
        }

        """

    private func tool(_ name: String, _ arguments: [String], in directory: String? = nil) throws {
        try run("/usr/bin/xcrun", [name] + arguments, in: directory)
    }

    /// Two checkouts with the same source, and the mapping from the first to the second.
    private func checkouts(
        in root: String, source: String, named name: String, folders: [String] = ["AppA", "AppB"]
    ) throws -> (old: String, new: String, mapping: PathMapping) {
        let old = root + "/" + folders[0]
        let new = root + "/" + folders[1]
        for checkout in [old, new] {
            try makeFolder(checkout + "/Sources")
            try makeFolder(checkout + "/build")
            try write(source, to: checkout + "/Sources/" + name)
        }
        return (old, new, try PathMapping(pairs: PathMapping.folderPairs([(old, new)])))
    }

    @Test(
        "The name tables of debug info are laid out as the compiler lays them out for the new paths",
        arguments: ["-gdwarf-4", "-gdwarf-5"])
    func debugNames(format: String) throws {
        try withScratchFolder { root in
            let (old, new, mapping) = try checkouts(in: root, source: lambdas, named: "tool.cc")
            for checkout in [old, new] {
                try tool(
                    "clang++", ["-std=c++17", "-g", format, "-c", checkout + "/Sources/tool.cc", "-o", "build/tool.o"],
                    in: checkout)
            }
            let built = try contents(of: new + "/build/tool.o")
            let original = try contents(of: old + "/build/tool.o")
            try #require(original.contains(bytes("(lambda at " + old + "/Sources/tool.cc:")))
            try #require(original.count == built.count)

            let tally = Tally()
            let replaced = try FilePatcher.patch(
                fileAt: old + "/build/tool.o", patterns: mapping.bytePatterns, tally: tally)
            #expect(replaced >= 4)
            #expect(tally.notes == [])
            #expect(tally["staleNameTables"] == 0)
            // One table of DWARF 5, or the tables of names and of types before it.
            #expect(tally["nameTables"] == (format == "-gdwarf-5" ? 1 : 2))
            let relocated = try contents(of: old + "/build/tool.o")
            #expect(relocated == built)

            // Replacing the paths alone leaves the names where their old hashes put them.
            var plain = original
            #expect(mapping.bytePatterns.reduce(0) { $0 + $1.replaceAll(in: &plain) } == replaced)
            #expect(plain != built)
        }
    }

    /// How the compiler laid out the name table of DWARF 5 in an object file: the kinds of
    /// entries with their numbers, and the places of the entries that others name as enclosing them.
    private func nameIndex(of object: String) throws -> (kinds: Substring, enclosing: Set<Substring>) {
        let dump = try output(of: "/usr/bin/xcrun", ["llvm-dwarfdump", "--debug-names", object])
        try #require(dump.status == 0, "\(dump.errors)")
        let kinds = try #require(dump.output.range(of: "Abbreviations ["))
        let buckets = try #require(dump.output.range(of: "Bucket 0 ["))
        var enclosing: Set<Substring> = []
        for line in dump.output.split(separator: "\n") {
            if let range = line.range(of: "DW_IDX_parent: Entry @ ") { enclosing.insert(line[range.upperBound...]) }
        }
        return (dump.output[kinds.upperBound..<buckets.lowerBound], enclosing)
    }

    @Test("Entries that change places take the numbers of their kinds and the places of what encloses them along")
    func debugNamesThatMove() throws {
        try withScratchFolder { root in
            let (old, new, _) = try checkouts(in: root, source: lambdas, named: "tool.cc")
            // Under names that are the same wherever the tests run. The hashes of the names decide
            // which entries change places, and with these names both of the above happen.
            let mapping = try PathMapping(pairs: PathMapping.folderPairs([("/ddporter/AppA", "/ddporter/AppB")]))
            for checkout in [old, new] {
                try tool(
                    "clang++",
                    ["-std=c++17", "-g", "-gdwarf-5", "-fdebug-prefix-map=" + root + "=/ddporter", "-c"]
                        + [checkout + "/Sources/tool.cc", "-o", "build/tool.o"],
                    in: checkout)
            }
            let original = try contents(of: old + "/build/tool.o")
            try #require(original.contains(bytes("(lambda at /ddporter/AppA/Sources/tool.cc:")))
            try #require(!original.contains(bytes(root)))
            let before = try nameIndex(of: old + "/build/tool.o")
            let after = try nameIndex(of: new + "/build/tool.o")
            try #require(!before.enclosing.isEmpty && before.enclosing != after.enclosing)
            try #require(before.kinds != after.kinds)

            let tally = Tally()
            try FilePatcher.patch(fileAt: old + "/build/tool.o", patterns: mapping.bytePatterns, tally: tally)
            #expect(tally["nameTables"] == 1)
            #expect(tally["staleNameTables"] == 0)
            #expect(try contents(of: old + "/build/tool.o") == contents(of: new + "/build/tool.o"))
        }
    }

    @Test(
        "A linked program and its debug symbols are the ones the linker and dsymutil make at the new place",
        arguments: ["-gdwarf-4", "-gdwarf-5"])
    func debugSymbols(format: String) throws {
        try withScratchFolder { root in
            let (old, new, mapping) = try checkouts(in: root, source: lambdas, named: "tool.cc")
            let main = "namespace tool { int count(int); }\nint main() { return tool::count(3) == 18 ? 0 : 1; }\n"
            for checkout in [old, new] {
                try write(main, to: checkout + "/Sources/main.cc")
                for name in ["tool", "main"] {
                    try tool(
                        "clang++",
                        ["-std=c++17", "-g", format, "-c", checkout + "/Sources/" + name + ".cc"]
                            + ["-o", "build/" + name + ".o"],
                        in: checkout)
                    // The linker notes when an object file was written, and what identifies the
                    // program is made from that as well.
                    try setModificationTime(of: checkout + "/build/" + name + ".o", seconds: 1_600_000_000)
                }
                try tool("clang++", ["build/tool.o", "build/main.o", "-o", "build/main"], in: checkout)
                try tool("dsymutil", ["build/main", "-o", "build/main.dSYM"], in: checkout)
            }
            let symbols = "main.dSYM/Contents/Resources/DWARF/main"
            let files = ["tool.o", "main.o", "main", symbols, "main.dSYM/Contents/Info.plist"]
            // dsymutil writes the tables of types with a hash of each type's name and of all that encloses it.
            let types = try output(of: "/usr/bin/xcrun", ["dwarfdump", "--apple-types", old + "/build/" + symbols])
            try #require(types.output.contains("DW_ATOM_qual_name_hash") == (format == "-gdwarf-4"))

            let tally = Tally()
            for file in files {
                try FilePatcher.patch(fileAt: old + "/build/" + file, patterns: mapping.bytePatterns, tally: tally)
            }
            // The tables of names and of types, or the one table of DWARF 5: in the object file and in the symbols.
            #expect(tally["nameTables"] == (format == "-gdwarf-5" ? 2 : 4))
            #expect(tally["staleNameTables"] == 0)
            for file in files {
                #expect(try contents(of: old + "/build/" + file) == contents(of: new + "/build/" + file), "\(file)")
            }
            #if arch(arm64)
            // The program is signed by the linker; signed again, it has the signature the linker gives it.
            #expect(tally["resignedFiles"] == 1)
            #expect(try output(of: "/usr/bin/codesign", ["--verify", "--strict", old + "/build/main"]).status == 0)
            #endif
        }
    }

    @Test("Object files inside a library and the halves of a file for two processors are each done alike")
    func librariesAndUniversalFiles() throws {
        try withScratchFolder { root in
            let (old, new, mapping) = try checkouts(in: root, source: lambdas, named: "tool.cc")
            for checkout in [old, new] {
                for processor in ["arm64", "x86_64"] {
                    try tool(
                        "clang++",
                        ["-std=c++17", "-g", "-arch", processor, "-c", checkout + "/Sources/tool.cc"]
                            + ["-o", "build/tool-" + processor + ".o"],
                        in: checkout)
                }
                // Without the time of the day in it, so that two libraries of the same files are the same.
                try tool("libtool", ["-static", "-D", "-o", "build/libtool.a", "build/tool-arm64.o"], in: checkout)
                try tool(
                    "lipo",
                    ["-create", "build/tool-arm64.o", "build/tool-x86_64.o", "-output", "build/tool-universal.o"],
                    in: checkout)
            }
            for file in ["/build/libtool.a", "/build/tool-universal.o"] {
                let tally = Tally()
                #expect(try FilePatcher.patch(fileAt: old + file, patterns: mapping.bytePatterns, tally: tally) >= 4)
                #expect(tally["nameTables"] >= 1, "\(file)")
                #expect(tally["staleNameTables"] == 0, "\(file)")
                #expect(try contents(of: old + file) == contents(of: new + file), "\(file)")
            }
        }
    }

    #if arch(arm64)
    @Test("A signed program is signed for what it holds once its paths are replaced")
    func codeSignature() throws {
        try withScratchFolder { root in
            let source = "#include <stdio.h>\nint main(void) {\n    puts(__FILE__);\n    return 0;\n}\n"
            let (old, new, mapping) = try checkouts(in: root, source: source, named: "main.c")
            // The linker signs what it writes for this processor; the system runs nothing unsigned.
            try tool("clang", [old + "/Sources/main.c", "-o", "build/main"], in: old)
            #expect(try output(of: "/usr/bin/codesign", ["--verify", old + "/build/main"]).status == 0)
            #expect(try output(of: old + "/build/main", []).output == old + "/Sources/main.c\n")

            // As a relocation does it: what is patched is the clone, a file that has never run. The
            // system remembers the signature of a file it ran; a program that is patched in that
            // same file is now and then killed when it is started again.
            let program = new + "/build/main"
            try Relocator.clone(from: old + "/build/main", to: program)
            let original = try contents(of: program)
            let tally = Tally()
            let before = try FileState(program)
            #expect(try FilePatcher.patch(fileAt: program, patterns: mapping.bytePatterns, tally: tally) >= 1)
            #expect(tally["resignedFiles"] == 1)
            #expect(try FileState(program) == before)
            // A program whose signature does not hold is not started.
            try #require(try output(of: "/usr/bin/codesign", ["--verify", "--strict", program]).status == 0)
            let ran = try output(of: program, [])
            #expect(ran.status == 0, "ended with \(ran.status) \(ran.errors)")
            #expect(ran.output == new + "/Sources/main.c\n")

            // With the paths replaced and nothing else, the signature is one of other bytes.
            var plain = original
            #expect(mapping.bytePatterns.reduce(0) { $0 + $1.replaceAll(in: &plain) } >= 1)
            try write(plain, to: root + "/unsigned")
            #expect(try output(of: "/usr/bin/codesign", ["--verify", root + "/unsigned"]).status != 0)
        }
    }

    @Test("A large universal program is signed for what it holds once its paths are replaced")
    func largeUniversalSignature() throws {
        try withScratchFolder { root in
            // Pages are hashed a few at a time: several megabytes of data make many such reads.
            let source = """
                #include <stdio.h>
                static const char filler[6 * 1024 * 1024] = {1};
                int main(int count, char **arguments) {
                    puts(__FILE__);
                    return filler[count * 4096] == 7;
                }

                """
            let (old, new, mapping) = try checkouts(in: root, source: source, named: "main.c")
            try tool(
                "clang", ["-arch", "arm64", "-arch", "x86_64", old + "/Sources/main.c", "-o", "build/main"], in: old)
            // The linker signs only the slice for this processor.
            let verify = ["--verify", "--strict", "--arch", "arm64"]
            #expect(try output(of: "/usr/bin/codesign", verify + [old + "/build/main"]).status == 0)
            let program = new + "/build/main"
            try Relocator.clone(from: old + "/build/main", to: program)
            #expect(try contents(of: program).count > 12 * 1024 * 1024)
            let tally = Tally()
            #expect(try FilePatcher.patch(fileAt: program, patterns: mapping.bytePatterns, tally: tally) >= 2)
            #expect(tally["resignedFiles"] == 1)
            try #require(try output(of: "/usr/bin/codesign", verify + [program]).status == 0)
            #expect(CodeSignature.isPresent(inFileAt: program))
            let ran = try output(of: program, [])
            #expect(ran.status == 0, "ended with \(ran.status) \(ran.errors)")
            #expect(ran.output == new + "/Sources/main.c\n")
        }
    }

    @Test("In a folder that is patched where it lies, a program that has run gets a file of its own")
    func programThatRuns() throws {
        try withScratchFolder { root in
            let (old, new, mapping) = try checkouts(in: root, source: WaitingProgram.source, named: "main.c")
            try tool("clang", [old + "/Sources/main.c", "-o", "build/main"], in: old)
            // The build folder is moved, not cloned: its files are the very ones that were built.
            try FileManager.default.removeItem(atPath: new + "/build")
            try FileManager.default.moveItem(atPath: old + "/build", toPath: new + "/build")
            let program = new + "/build/main"
            try setModificationTime(of: program, seconds: 1_600_000_000)
            try setModificationTime(of: new + "/build", seconds: 1_600_000_100)
            let before = try FileState(program)

            // The system remembers the signature of a program it runs, for the file and not for
            // its path. Other bytes in that same file end the program the next time it is started.
            let running = try WaitingProgram(program)
            defer { running.finish() }
            #expect(running.said == old + "/Sources/main.c\n")

            let tally = Tally()
            Relocator.patchTree(at: new + "/build", mapping: mapping, tally: tally, renewingSignedCode: true)
            #expect(tally.notes == [])
            #expect(tally["resignedFiles"] == 1)
            #expect(tally["renewedFiles"] == 1)
            // Another file, with the permissions, the size and the time of the one it replaces, in
            // a folder that holds nothing else and has kept its own time.
            let after = try FileState(program)
            #expect(after.inode != before.inode)
            #expect(after.permissions == before.permissions)
            #expect(after.size == before.size)
            #expect(after.modifiedSeconds == 1_600_000_000 && after.modifiedNanoseconds == 123_456_789)
            let folder = try FileState(new + "/build")
            #expect(folder.modifiedSeconds == 1_600_000_100 && folder.modifiedNanoseconds == 123_456_789)
            #expect(try FileManager.default.contentsOfDirectory(atPath: new + "/build") == ["main"])

            try #require(try output(of: "/usr/bin/codesign", ["--verify", "--strict", program]).status == 0)
            let ran = try output(of: program, [])
            #expect(ran.status == 0, "ended with \(ran.status) \(ran.errors)")
            #expect(ran.output == new + "/Sources/main.c\n")
            // The one that still runs has the file it was started from, and ends as it would have.
            #expect(running.finish() == 0)
        }
    }

    @Test(
        "A relocation writes into the programs of its own clone, and gives those of a folder that was there new files")
    func relocationOfPrograms() throws {
        try withScratchFolder { root in
            let (old, new, _) = try checkouts(in: root, source: WaitingProgram.source, named: "main.c")
            try tool("clang", [old + "/Sources/main.c", "-o", "build/main"], in: old)
            let original = try FileState(old + "/build/main")
            func relocate(clones: Bool) throws -> String {
                try Relocation(
                    oldWorktree: old, newWorktree: new, oldBuildFolder: old + "/build",
                    newBuildFolder: new + "/build", clones: clones, alignsSourceTimes: false, refreshesModules: false
                ).run().summary
            }
            // What a relocation has cloned itself has never run, and is written to.
            try FileManager.default.removeItem(atPath: new + "/build")
            let cloned = try relocate(clones: true)
            #expect(cloned.contains("1 code signatures\n"), "\(cloned)")
            #expect(try output(of: new + "/build/main", []).output == new + "/Sources/main.c\n")

            // A copy that somebody else made may have: the program in it is replaced.
            try FileManager.default.removeItem(atPath: new + "/build")
            try Relocator.clone(from: old + "/build", to: new + "/build")
            let copied = try FileState(new + "/build/main")
            let patched = try relocate(clones: false)
            #expect(patched.contains("1 code signatures (1 in a new file)\n"), "\(patched)")
            #expect(try FileState(new + "/build/main").inode != copied.inode)
            #expect(try output(of: new + "/build/main", []).output == new + "/Sources/main.c\n")
            #expect(try FileState(old + "/build/main") == original)
        }
    }

    @Test("A file of signed code that is written to stays the file it is, unless told otherwise")
    func renewal() throws {
        try withScratchFolder { root in
            let (old, _, mapping) = try checkouts(in: root, source: WaitingProgram.source, named: "main.c")
            try tool("clang", ["-c", old + "/Sources/main.c", "-o", "build/main.o"], in: old)
            try tool("clang", ["build/main.o", "-o", "build/main"], in: old)
            // An object file is not signed: the system never runs it, and it stays the file it is.
            #expect(!CodeSignature.isPresent(inFileAt: old + "/build/main.o"))
            #expect(CodeSignature.isPresent(inFileAt: old + "/build/main"))
            #expect(!CodeSignature.isPresent(inFileAt: old + "/Sources/main.c"))
            let object = try FileState(old + "/build/main.o")
            let program = try FileState(old + "/build/main")
            let tally = Tally()
            for file in ["/build/main.o", "/build/main"] {
                #expect(
                    try FilePatcher.patch(
                        fileAt: old + file, patterns: mapping.bytePatterns, tally: tally, renewingSignedCode: true)
                        >= 1)
            }
            #expect(tally["renewedFiles"] == 1)
            #expect(try FileState(old + "/build/main.o") == object)
            #expect(try FileState(old + "/build/main").inode != program.inode)
            // Nothing to replace, nothing renewed.
            let again = try FileState(old + "/build/main")
            #expect(
                try FilePatcher.patch(
                    fileAt: old + "/build/main", patterns: mapping.bytePatterns, tally: tally,
                    renewingSignedCode: true) == 0)
            #expect(try FileState(old + "/build/main") == again)
        }
    }
    #endif

    /// A program that says which of its functions ran.
    private let counted = """
        int twice(int value) { return value * 2; }
        int unused(int value) { return value + 1; }
        int main(void) { return twice(21) == 42 ? 0 : 1; }

        """
    private let counting = ["-fprofile-instr-generate", "-fcoverage-mapping"]

    /// Runs a program that counts, and returns the report of what ran in it.
    private func report(of program: String, profile: String) throws -> String {
        let ran = try output(of: program, [], environment: ["LLVM_PROFILE_FILE": profile + ".profraw"])
        try #require(ran.status == 0, "\(program) ended with \(ran.status) \(ran.errors)")
        try tool("llvm-profdata", ["merge", "-o", profile + ".profdata", profile + ".profraw"])
        let exported = try output(
            of: "/usr/bin/xcrun",
            ["llvm-cov", "export", "-format=lcov", program, "-instr-profile=" + profile + ".profdata"])
        try #require(exported.status == 0, "\(exported.errors)")
        return exported.output
    }

    /// How many bytes the list of sources takes in a file, as the header before it says.
    private func listSize(in file: String) throws -> Int {
        let descriptor = open(file, O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let image = try #require(MachOFile.images(descriptor: descriptor).first)
        let section = try #require(
            MachOFile.sections(descriptor: descriptor, image: image).first { $0.name == "__llvm_covmap" })
        let start = section.range.lowerBound
        // Four numbers of four bytes: the second is the size of the list.
        let header = try #require(MachOFile.read(start..<(start + 16), from: descriptor))
        return Int(try #require(header.littleEndian(at: 4)))
    }

    @Test("The coverage data of a relocated object file is what the compiler writes at the new place")
    func coverageOfAnObjectFile() throws {
        try withScratchFolder { root in
            let (old, new, _) = try checkouts(in: root, source: counted, named: "main.c")
            // Under names that are the same wherever the tests run. The compiler packs the list of
            // sources, and how small a list packs depends on every letter in it. These two pack
            // to the same size, and only then can a relocated file be the compiler's byte for byte.
            let mapping = try PathMapping(pairs: PathMapping.folderPairs([("/ddporter/AppA", "/ddporter/AppB")]))
            for checkout in [old, new] {
                try tool(
                    "clang",
                    counting + ["-fcoverage-prefix-map=" + root + "=/ddporter", "-c"]
                        + [checkout + "/Sources/main.c", "-o", "build/main.o"],
                    in: checkout)
            }
            // Packed, the paths are not found by a search, and wherever a function refers to the
            // list it names it by a hash of it.
            let original = try contents(of: old + "/build/main.o")
            let built = try contents(of: new + "/build/main.o")
            try #require(!original.contains(bytes("/ddporter/AppA")) && !original.contains(bytes(root)))
            try #require(original.count == built.count && original != built)
            try #require(try listSize(in: old + "/build/main.o") == listSize(in: new + "/build/main.o"))
            let tally = Tally()
            try FilePatcher.patch(fileAt: old + "/build/main.o", patterns: mapping.bytePatterns, tally: tally)
            #expect(tally["coverageLists"] == 1)
            #expect(tally["coverageListsKept"] == 0 && tally["coverageUnknown"] == 0)
            #expect(try contents(of: old + "/build/main.o") == built)
        }
    }

    @Test(
        "A list of sources that packs to another size than the old one names the sources at the new place as well",
        arguments: [["aaaaaaaa", "qwfpgjlu"], ["qwfpgjlu", "aaaaaaaa"]])
    func coverageOfAnotherSize(folders: [String]) throws {
        try withScratchFolder { root in
            let (old, new, _) = try checkouts(in: root, source: counted, named: "main.c", folders: folders)
            let mapping = try PathMapping(
                pairs: PathMapping.folderPairs([("/ddporter/" + folders[0], "/ddporter/" + folders[1])]))
            for checkout in [old, new] {
                try tool(
                    "clang",
                    counting + ["-fcoverage-prefix-map=" + root + "=/ddporter"]
                        + [checkout + "/Sources/main.c", "-o", "build/main"],
                    in: checkout)
            }
            // A name of one letter packs smaller than one of many: the list of the new place has
            // no room where the old one lies, or leaves room there.
            let sizes = try [old, new].map { try listSize(in: $0 + "/build/main") }
            try #require(sizes[0] != sizes[1] && (sizes[0] < sizes[1]) == (folders[0] == "aaaaaaaa"), "\(sizes)")

            let program = root + "/moved/main"
            try makeFolder(root + "/moved")
            try Relocator.clone(from: old + "/build/main", to: program)
            let tally = Tally()
            try FilePatcher.patch(fileAt: program, patterns: mapping.bytePatterns, tally: tally)
            #expect(tally["coverageLists"] == 1)
            #expect(tally["coverageListsKept"] == 0 && tally["coverageUnknown"] == 0)
            #expect(try listSize(in: program) == sizes[0])
            let after = try report(of: program, profile: root + "/after")
            #expect(after.contains("SF:/ddporter/" + folders[1] + "/Sources/main.c\n"), "\(after)")
            #expect(!after.contains(folders[0]))
            #expect(after.contains("FNDA:1,twice\n"))
            #expect(after.contains("FNDA:0,unused\n"))
        }
    }

    @Test("A coverage report of a relocated program lists its sources at the new place")
    func coverage() throws {
        try withScratchFolder { root in
            let (old, new, mapping) = try checkouts(in: root, source: counted, named: "main.c")
            try tool("clang", counting + [old + "/Sources/main.c", "-o", "build/main"], in: old)
            // The compiler packs the list of sources; no search finds a path in it.
            let before = try report(of: old + "/build/main", profile: root + "/before")
            try #require(before.contains("SF:" + old + "/Sources/main.c\n"))

            // The clone is patched, a file that has not run: see the test of the signature.
            let program = new + "/build/main"
            try Relocator.clone(from: old + "/build/main", to: program)
            let tally = Tally()
            try FilePatcher.patch(fileAt: program, patterns: mapping.bytePatterns, tally: tally)
            #expect(tally["coverageLists"] == 1)
            #expect(tally["coverageListsKept"] == 0 && tally["coverageUnknown"] == 0)
            let after = try report(of: program, profile: root + "/after")
            #expect(after.contains("SF:" + new + "/Sources/main.c\n"))
            #expect(!after.contains(old))
            // The program ran and was counted: one function was called, one was not.
            #expect(after.contains("FNDA:1,twice\n"))
            #expect(after.contains("FNDA:0,unused\n"))
            #expect(
                Relocator.leftovers(at: new + "/build", patterns: PathMapping.patterns(finding: mapping.pairs)) == [])
        }
    }
}

extension BytePattern {
    /// Replaces the pattern wherever its bytes stand, and returns how often.
    fileprivate func replaceAll(in data: inout [UInt8]) -> Int {
        var count = 0
        var index = 0
        while index + old.count <= data.count {
            if data[index] == old[0], Array(data[index..<index + old.count]) == old {
                data.replaceSubrange(index..<index + old.count, with: new)
                index += old.count
                count += 1
            } else {
                index += 1
            }
        }
        return count
    }
}
