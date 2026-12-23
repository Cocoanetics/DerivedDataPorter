import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Path mapping")
struct PathMappingTests {
    @Test("Canonical and Xcode alias paths relocate parents in both spellings")
    func canonicalAliases() throws {
        let old = "/private/var/tmp/porter-old/App-agent-01"
        let new = "/private/var/tmp/porter-new/App-agent-02"
        let pairs = PathMapping.folderPairs([(old: old, new: new)])
        let mapping = try PathMapping(pairs: pairs)
        for (from, to) in [(old, new), (String(old.dropFirst(8)), String(new.dropFirst(8)))] {
            #expect(mapping.replacing(in: from + "/Sources/main.swift") == to + "/Sources/main.swift")
            #expect(mapping.reversing(in: to + "/Sources/main.swift") == from + "/Sources/main.swift")
            #expect(PathMapping.patterns(finding: pairs).contains { text($0.old) == from })
        }
    }

    /// A package stands beside each of the two checkouts under a name that begins with theirs.
    private let beside = BytePattern.Siblings(ofOld: [bytes("Shared")], ofNew: [bytes("Shared")])

    @Test("Paths of different lengths are refused")
    func refusesAnotherLength() {
        #expect(throws: PorterError.self) {
            _ = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/Application")])
        }
    }

    @Test("Paths of one length but different depths are refused, as JSON spells them in other lengths")
    func refusesAnotherDepth() {
        #expect(throws: PorterError.self) {
            _ = try PathMapping(pairs: [.init(old: "/r/aaa/main_0000000000", new: "/r/b/b/work_0000000000")])
        }
        #expect(throws: PorterError.self) {
            _ = try PathMapping(pairs: [], ancestors: [.init(old: "/pool/abc", new: "/pool/a/b")])
        }
    }

    @Test("Each path is looked for as it is and as JSON writes it, the longest first")
    func patterns() throws {
        let mapping = try PathMapping(pairs: [
            .init(old: "/work/AppA", new: "/work/AppB"),
            .init(old: "/work/AppA-build", new: "/work/AppB-build"),
            .init(old: "/work/same", new: "/work/same"),
        ])
        let anywhere = mapping.patterns.filter { $0.context == .anywhere }
        #expect(
            anywhere.map { text($0.old) } == [
                "\\/work\\/AppA-build", "/work/AppA-build", "\\/work\\/AppA", "/work/AppA",
            ])
        #expect(
            anywhere.map { text($0.new) } == [
                "\\/work\\/AppB-build", "/work/AppB-build", "\\/work\\/AppB", "/work/AppB",
            ])
        #expect(mapping.relativePatterns.map { text($0.old) } == ["AppA/", "AppA-build/"])
        #expect(mapping.patterns.map(\.old.count) == mapping.patterns.map(\.old.count).sorted(by: >))
        #expect(mapping.bytePatterns.count == mapping.patterns.count)
    }

    @Test("A path with a space is also replaced as file lists write it, a neighbour's path is not")
    func shellSpelling() throws {
        let mapping = try PathMapping(pairs: [
            .init(old: "/work/a b/App", new: "/work/c d/App", siblings: beside),
            .init(old: "/work/AppA", new: "/work/AppB"),
        ])
        #expect(mapping.escapedPatterns.map { text($0.old) } == ["/work/a\\ b/App"])
        #expect(mapping.escapedPatterns.map { text($0.new) } == ["/work/c\\ d/App"])
        #expect(mapping.patterns.contains { $0.old == mapping.escapedPatterns[0].old })
        var list = bytes("/work/a\\ b/App/Sources/main.swift\n/work/a\\ b/AppShared/Sources/x.swift\n")
        #expect(mapping.escapedPatterns[0].apply(to: &list) == 1)
        #expect(text(list) == "/work/c\\ d/App/Sources/main.swift\n/work/a\\ b/AppShared/Sources/x.swift\n")
    }

    @Test("A distinctive name that turns the spelling with backslashes into the new one needs no search of its own")
    func noShellSpellingForADistinctiveName() throws {
        let mapping = try PathMapping(
            pairs: [.init(old: "/work/a b/App-agent-01", new: "/work/a b/App-agent-02")]
                + PathMapping.distinctiveNamePairs(oldFolder: "App-agent-01", newFolder: "App-agent-02"))
        #expect(mapping.escapedPatterns.isEmpty)
    }

    @Test("Paths with different numbers of spaces are refused, as file lists spell them in other lengths")
    func refusesAnotherNumberOfSpaces() {
        #expect(throws: PorterError.self) {
            _ = try PathMapping(pairs: [.init(old: "/work/a b/App", new: "/work/abc/App")])
        }
        #expect(throws: PorterError.self) {
            _ = try PathMapping(pairs: [.init(old: "/work/abc/App", new: "/work/a b/App")])
        }
    }

    @Test("A relative spelling that another pattern already replaces gets no search of its own")
    func noRelativePatternForADistinctiveName() throws {
        let mapping = try PathMapping(
            pairs: [.init(old: "/work/App-agent-01", new: "/work/App-agent-02")]
                + PathMapping.distinctiveNamePairs(oldFolder: "App-agent-01", newFolder: "App-agent-02"))
        #expect(mapping.relativePatterns.isEmpty)
    }

    @Test("A string is replaced in both directions, a neighbour's path in neither")
    func replacesStrings() throws {
        let mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB", siblings: beside)])
        #expect(mapping.replacing(in: "/work/AppA/Sources/main.c") == "/work/AppB/Sources/main.c")
        #expect(mapping.reversing(in: "/work/AppB/Sources/main.c") == "/work/AppA/Sources/main.c")
        #expect(mapping.replacing(in: "-I/work/AppAShared/include") == "-I/work/AppAShared/include")
        // A package named after the copy: checked against the old paths, it must not get the old name.
        #expect(mapping.reversing(in: "-I/work/AppBShared/include") == "-I/work/AppBShared/include")
        #expect(mapping.replacing(in: "nothing to replace") == "nothing to replace")
    }

    @Test("Without knowing the neighbours their paths would move along")
    func withoutNeighbours() throws {
        let mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB")])
        #expect(mapping.replacing(in: "-I/work/AppAShared/include") == "-I/work/AppBShared/include")
        #expect(mapping.reversing(in: "-I/work/AppBShared/include") == "-I/work/AppAShared/include")
    }

    @Test("Bytes are turned back with every pattern, a relative spelling included")
    func reversesBytes() throws {
        let mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB", siblings: beside)])
        let moved = bytes("/work/AppB/x") + [0] + bytes("AppB/y") + [0] + bytes("\\/work\\/AppB /work/AppBShared")
        let original = bytes("/work/AppA/x") + [0] + bytes("AppA/y") + [0] + bytes("\\/work\\/AppA /work/AppBShared")
        #expect(mapping.reversing(moved) == original)
        #expect(mapping.reversing(value: moved) == original)
    }

    @Test("A number of another length is replaced where no digit follows it")
    func resizing() {
        let folder = PathMapping.Resizing(old: bytes("pch-99"), new: bytes("pch-100"))
        var value = bytes("pch-99/a.h pch-991/b.h pch-99")
        #expect(folder.apply(to: &value) == 2)
        #expect(text(value) == "pch-100/a.h pch-991/b.h pch-100")
        #expect(folder.apply(to: &value, reversed: true) == 2)
        #expect(text(value) == "pch-99/a.h pch-991/b.h pch-99")

        var longer = bytes("pch-1000/a.h")
        #expect(folder.apply(to: &longer, reversed: true) == 0)
    }

    @Test("A value that may change its length is turned back with the numbered folders too")
    func reversesValues() throws {
        var mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB")])
        mapping.resizedFolders = [.init(old: bytes("pch-99"), new: bytes("pch-100"))]
        #expect(text(mapping.reversing(value: bytes("/work/AppB/pch-100/a.h"))) == "/work/AppA/pch-99/a.h")
        #expect(text(mapping.reversing(bytes("/work/AppB/pch-100/a.h"))) == "/work/AppA/pch-100/a.h")
        #expect(mapping.replacing(in: "/work/AppA/pch-99/a.h") == "/work/AppB/pch-100/a.h")
        #expect(mapping.reversing(in: "/work/AppB/pch-100/a.h") == "/work/AppA/pch-99/a.h")
    }

    @Test("The folder's name before a dot begins a bundle identifier")
    func identifierPrefix() throws {
        let mapping = try PathMapping(pairs: [], oldFolder: "AppA", newFolder: "AppB")
        #expect(mapping.identifierPrefix?.old == "AppA.")
        #expect(mapping.identifierPrefix?.new == "AppB.")
        #expect(mapping.replacing(in: "AppA.Tool") == "AppB.Tool")
        #expect(mapping.reversing(in: "AppB.Tool") == "AppA.Tool")
        #expect(mapping.replacing(in: "com.AppA.Tool") == "com.AppA.Tool")
        // In a file the name counts only as the beginning of a value.
        #expect(mapping.patterns.map(\.context) == [.startOfPackedValue])

        #expect(try PathMapping(pairs: [], oldFolder: "App", newFolder: "AppB").identifierPrefix == nil)
        #expect(try PathMapping(pairs: [], oldFolder: "AppA", newFolder: "AppA").identifierPrefix == nil)
    }

    @Test("The folders above two checkouts of one name are found up to where they agree")
    func ancestorPairs() {
        func pairs(_ old: String, _ new: String) -> [[String]] {
            PathMapping.ancestorPairs(oldWorktree: old, newWorktree: new).map { [$0.old, $0.new] }
        }
        #expect(pairs("/pool/a/App", "/pool/b/App") == [["/pool/a", "/pool/b"]])
        #expect(pairs("/pool/a/x/App", "/pool/b/x/App") == [["/pool/a/x", "/pool/b/x"], ["/pool/a", "/pool/b"]])
        #expect(pairs("/pool/AppA", "/pool/AppB").isEmpty)
        #expect(pairs("/pool/a/App", "/pool/a/App").isEmpty)
        #expect(pairs("/pool/long/App", "/pool/b/App").isEmpty)
        #expect(pairs("/pool/abc/App", "/pool/a/b/App").isEmpty)
    }

    @Test("Under different folders, what stands beside the checkout is expected beside the copy")
    func differentParents() throws {
        let ancestors = PathMapping.ancestorPairs(oldWorktree: "/pool/a/App", newWorktree: "/pool/b/App")
        for siblings in [BytePattern.Siblings(), beside] {
            let mapping = try PathMapping(
                pairs: [.init(old: "/pool/a/App", new: "/pool/b/App", siblings: siblings)], ancestors: ancestors)
            #expect(mapping.replacing(in: "/pool/a") == "/pool/b")
            #expect(mapping.replacing(in: "/pool/a/App/main.c") == "/pool/b/App/main.c")
            #expect(mapping.replacing(in: "/pool/a/AppShared/include") == "/pool/b/AppShared/include")
            #expect(mapping.reversing(in: "/pool/b/AppShared/include") == "/pool/a/AppShared/include")
            #expect(mapping.replacing(in: "/pool/ab/App") == "/pool/ab/App")
        }
    }

    @Test("A folder is also written relative to a folder above it")
    func relativePattern() throws {
        let pair = PathMapping.Pair(old: "/pool/scratch/a", new: "/pool/scratch/b")
        let pattern = try #require(PathMapping.relativePattern(for: pair))
        #expect(text(pattern.old) == "a/")
        #expect(text(pattern.new) == "b/")
        #expect(
            pattern.context
                == .relativePath(after: [bytes("scratch/"), []], inside: ["/pool/scratch/a", "/pool/scratch/b"]))
        // With nothing in common but the root, and with ends of different lengths, there is none.
        #expect(PathMapping.relativePattern(for: .init(old: "/a/x", new: "/b/x")) == nil)
        #expect(PathMapping.relativePattern(for: .init(old: "/pool/a", new: "/pool/bb")) == nil)
    }

    @Test("A relative spelling is replaced where it begins a string that names something in the folder")
    func relativeSpelling() throws {
        try withScratchFolder { root in
            let old = root + "/scratch/a"
            try write("int x;", to: old + "/checkouts/package/file.c")
            let pattern = try #require(PathMapping.relativePattern(for: .init(old: old, new: root + "/scratch/b")))
            // Strings as a file table keeps them: one after the other, each ended by a zero byte.
            func replaced(_ string: String, reversed: Bool = false) -> String {
                var value = [0] + bytes(string) + [0]
                pattern.apply(to: &value, reversed: reversed)
                return text(Array(value.dropFirst().dropLast()))
            }
            #expect(replaced("scratch/a/checkouts/package/file.c") == "scratch/b/checkouts/package/file.c")
            #expect(replaced("a/checkouts/package/file.c") == "b/checkouts/package/file.c")
            // A folder of the same name somewhere else, and a file the moved folder does not have.
            #expect(replaced("data/a/checkouts/package/file.c") == "data/a/checkouts/package/file.c")
            #expect(replaced("a/checkouts/package/other.c") == "a/checkouts/package/other.c")
            // Turning back asks no file system.
            #expect(replaced("scratch/b/anything", reversed: true) == "scratch/a/anything")
        }
    }

    @Test("A long, numbered folder name can be told apart from everything else")
    func isDistinctive() {
        #expect(PathMapping.isDistinctive("MissionControl-agent-07"))
        #expect(PathMapping.isDistinctive("App-agent-01"))
        #expect(!PathMapping.isDistinctive("AppA"))
        #expect(!PathMapping.isDistinctive("Application"))
        #expect(!PathMapping.isDistinctive("1234567890"))
        #expect(!PathMapping.isDistinctive("App-01"))
    }

    @Test("A distinctive name is replaced in every spelling the build systems derive from it")
    func distinctiveNames() {
        let pairs = PathMapping.distinctiveNamePairs(
            oldFolder: "App-agent-01", newFolder: "App-agent-02",
            siblings: .init(ofOld: [bytes("-shared")], ofNew: [bytes("-Shared.2")]))
        #expect(pairs.map(\.old) == ["App-agent-01", "app-agent-01", "App_agent_01", "app_agent_01"])
        #expect(pairs.map(\.new) == ["App-agent-02", "app-agent-02", "App_agent_02", "app_agent_02"])
        // A neighbour's name goes on in the same spelling.
        #expect(pairs.map { $0.siblings.ofOld.map(text) } == [["-shared"], ["-shared"], ["_shared"], ["_shared"]])
        #expect(
            pairs.map { $0.siblings.ofNew.map(text) } == [["-Shared.2"], ["-shared.2"], ["_Shared_2"], ["_shared_2"]])

        // Spellings that come out the same are looked for once.
        #expect(
            PathMapping.distinctiveNamePairs(oldFolder: "appagent01", newFolder: "appagent02").map(\.old) == [
                "appagent01"
            ])
        #expect(PathMapping.distinctiveNamePairs(oldFolder: "AppA", newFolder: "AppB").isEmpty)
        #expect(PathMapping.distinctiveNamePairs(oldFolder: "App-agent-01", newFolder: "App-agent-01").isEmpty)
        #expect(PathMapping.distinctiveNamePairs(oldFolder: "App-agent-01", newFolder: "App-agent-100").isEmpty)
    }

    @Test("A distinctive name is replaced on its own, the name of a neighbour is not")
    func distinctiveNamesInAMapping() throws {
        let siblings = BytePattern.Siblings(ofOld: [bytes("-shared")], ofNew: [bytes("-shared")])
        let mapping = try PathMapping(
            pairs: [.init(old: "/work/App-agent-01", new: "/work/App-agent-02", siblings: siblings)]
                + PathMapping.distinctiveNamePairs(
                    oldFolder: "App-agent-01", newFolder: "App-agent-02", siblings: siblings))
        #expect(mapping.replacing(in: "PACKAGE:App-agent-01 app_agent_01") == "PACKAGE:App-agent-02 app_agent_02")
        #expect(
            mapping.replacing(in: "app-agent-01-shared App_agent_01_shared")
                == "app-agent-01-shared App_agent_01_shared")
        #expect(
            mapping.reversing(in: "app-agent-02-shared app_agent_02_shared")
                == "app-agent-02-shared app_agent_02_shared")
        #expect(mapping.reversing(in: "app_agent_02.Tool") == "app_agent_01.Tool")
    }

    @Test("A plain name is replaced only where it is the identity of the package")
    func identityPairs() throws {
        let pairs = PathMapping.packageIdentityPairs(oldFolder: "AppA", newFolder: "AppB", siblings: beside)
        #expect(
            pairs.map(\.old) == [
                "PACKAGE:AppA", "PACKAGE-PRODUCT:AppA_", "PACKAGE-TARGET:AppA", "PACKAGE-RESOURCE:AppA",
                "IDENTIFIER\":\"AppA.", "--bundle-identifier\",\"AppA.", "<string>AppA.", "<string>AppA</string>",
                "/BuildToolPluginIntermediates/appa.output", "/plugins/outputs/appa/",
            ])
        #expect(pairs.map(\.new).first == "PACKAGE:AppB")
        #expect(pairs.map(\.new).last == "/plugins/outputs/appb/")
        // Where nothing but the name ends the pattern, the name of a neighbour can follow.
        #expect(
            pairs.map { $0.siblings.ofOld.isEmpty } == [
                false, true, false, false, true, true, true, true, true, true,
            ])

        let mapping = try PathMapping(pairs: pairs)
        #expect(
            mapping.replacing(in: "PACKAGE-TARGET:AppA PACKAGE-PRODUCT:AppA_Tool")
                == "PACKAGE-TARGET:AppB PACKAGE-PRODUCT:AppB_Tool")
        #expect(mapping.replacing(in: "PACKAGE-TARGET:AppAShared AppA") == "PACKAGE-TARGET:AppAShared AppA")
        #expect(mapping.reversing(in: "PACKAGE-TARGET:AppBShared") == "PACKAGE-TARGET:AppBShared")

        #expect(PathMapping.packageIdentityPairs(oldFolder: "App", newFolder: "AppB").isEmpty)
        #expect(PathMapping.packageIdentityPairs(oldFolder: "AppA", newFolder: "AppA").isEmpty)
    }

    @Test("A neighbour's name that goes on past the suffix of a pattern is left alone")
    func identityPairsWithSuffix() throws {
        let neighbours = BytePattern.Siblings(
            ofOld: [bytes("_Shared"), bytes(".Kit")], ofNew: [bytes("_Shared"), bytes(".Kit")])
        let pairs = PathMapping.packageIdentityPairs(oldFolder: "AppA", newFolder: "AppB", siblings: neighbours)
        #expect(pairs.first { $0.old == "PACKAGE-PRODUCT:AppA_" }?.siblings.ofOld == [bytes("Shared")])
        #expect(pairs.first { $0.old == "<string>AppA." }?.siblings.ofOld == [bytes("Kit")])

        let mapping = try PathMapping(pairs: pairs)
        #expect(
            mapping.replacing(in: "PACKAGE-PRODUCT:AppA_Shared_Lib PACKAGE-PRODUCT:AppA_Tool")
                == "PACKAGE-PRODUCT:AppA_Shared_Lib PACKAGE-PRODUCT:AppB_Tool")
        #expect(
            mapping.replacing(in: "<string>AppA.Kit.Tests</string> IDENTIFIER\":\"AppA.Kit IDENTIFIER\":\"AppA.Tool")
                == "<string>AppA.Kit.Tests</string> IDENTIFIER\":\"AppA.Kit IDENTIFIER\":\"AppB.Tool")
        #expect(mapping.reversing(in: "PACKAGE-PRODUCT:AppB_Shared_Lib") == "PACKAGE-PRODUCT:AppB_Shared_Lib")
        #expect(mapping.replacing(in: "PACKAGE:AppA_Shared PACKAGE:AppA") == "PACKAGE:AppA_Shared PACKAGE:AppB")
    }

    @Test("What stands beside a folder under a longer name is read from the file system")
    func siblingEndings() throws {
        try withScratchFolder { root in
            for name in ["AppA", "AppAShared", "AppA2", "AppB", "Other"] { try makeFolder(root + "/" + name) }
            try write("a file counts as well", to: root + "/AppA.txt")

            #expect(PathMapping.siblingEndings(of: root + "/AppA").map(text) == [".txt", "2", "Shared"])
            #expect(
                PathMapping.siblingEndings(of: root + "/AppA", besides: [root + "/AppAShared"]).map(text) == [
                    ".txt", "2",
                ])
            // The folder itself need not exist.
            #expect(PathMapping.siblingEndings(of: root + "/App").map(text) == ["A", "A.txt", "A2", "AShared", "B"])
            #expect(PathMapping.siblingEndings(of: root + "/Other").isEmpty)
            #expect(PathMapping.siblingEndings(of: root + "/missing/AppA").isEmpty)
            #expect(PathMapping.siblingEndings(of: "/").isEmpty)
            #expect(PathMapping.siblingEndings(of: "AppA").isEmpty)
        }
    }

    @Test("A folder that moves as well is no neighbour")
    func folderPairs() throws {
        try withScratchFolder { root in
            for name in ["AppA", "AppA-build", "AppAShared", "AppB", "AppB2", "AppBShared"] {
                try makeFolder(root + "/" + name)
            }
            let pairs = PathMapping.folderPairs([
                (root + "/AppA", root + "/AppB"), (root + "/AppA-build", root + "/AppB-build"),
            ]).filter { $0.old.hasPrefix(root + "/") }
            #expect(pairs.map(\.old) == [root + "/AppA", root + "/AppA-build"])
            #expect(pairs.map(\.new) == [root + "/AppB", root + "/AppB-build"])
            #expect(pairs[0].siblings.ofOld.map(text) == ["Shared"])
            #expect(pairs[0].siblings.ofNew.map(text) == ["2", "Shared"])
            #expect(pairs[1].siblings == BytePattern.Siblings())
        }
    }

    @Test("A search for a path does not find the neighbour's, in either spelling")
    func finding() {
        let patterns = PathMapping.patterns(finding: [
            .init(old: "/work/AppA", new: "/work/AppB", siblings: .init(ofOld: [bytes("Shared")]))
        ])
        #expect(patterns.map { text($0.old) } == ["/work/AppA", "\\/work\\/AppA"])
        #expect(patterns.map { text($0.new) } == ["/work/AppA", "\\/work\\/AppA"])
        var plain = bytes("/work/AppA/x /work/AppAShared/y /work/AppA")
        #expect(patterns[0].apply(to: &plain) == 2)
        var escaped = bytes(#"{"a":"\/work\/AppA\/x","b":"\/work\/AppAShared\/y"}"#)
        #expect(patterns[1].apply(to: &escaped) == 1)
    }

    @Test("A search for a path with a space finds it as file lists write it when asked, not a neighbour's")
    func findingShellSpelling() {
        let folder = PathMapping.Pair(old: "/work/a b", new: "/work/a b", siblings: .init(ofOld: [bytes(" 2")]))
        #expect(PathMapping.patterns(finding: [folder]).count == 2)
        let patterns = PathMapping.patterns(finding: [folder], escaped: true)
        #expect(patterns.map { text($0.old) } == ["/work/a b", "\\/work\\/a b", "/work/a\\ b"])
        var list = bytes("/work/a\\ b/main.swift /work/a\\ b\\ 2/main.swift\n")
        #expect(patterns[2].apply(to: &list) == 1)
        // Without a space there is no third spelling.
        #expect(PathMapping.patterns(finding: [.init(old: "/work/AppA", new: "/work/AppA")], escaped: true).count == 2)
    }

    @Test("A path is resolved to the one the file system knows it by")
    func canonical() throws {
        try withScratchFolder { root in
            try makeFolder(root + "/real/folder")
            try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/real")
            #expect(canonicalPath(root + "/link/folder/") == root + "/real/folder")
            #expect(canonicalPath(root + "/real/./folder/../folder") == root + "/real/folder")
            // What does not exist is only tidied.
            #expect(canonicalPath(root + "/missing/../absent/") == root + "/absent")
        }
    }
}
