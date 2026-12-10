import Foundation
import Testing

@testable import DerivedDataPorter

/// The reference build: a manifest for a checkout `/work/AppA`, and what llbuild itself stored
/// in its database when it ran that manifest, and the same manifest for a checkout `/work/AppB`.
/// Beside the checkouts stand `/work/AppAShared` and `/work/AppBShared`, which both builds name.
@Suite("llbuild's rule signatures")
struct SignatureTests {
    private let manifest: BuildManifest
    private let rules: [Fixture.Rule]
    private let movedRules: [Fixture.Rule]

    /// The rule for the files below the directory that is an input, and the node of that directory.
    private let treeRule =
        bytes("S") + [23, 0, 0, 0] + bytes("/work/AppB/Sources/Tool") + [UInt8](repeating: 0, count: 8)
    private let treeNode = bytes("N/work/AppB/Sources/Tool/")

    init() throws {
        manifest = try BuildManifest(contentsOf: try Fixture.path("manifest.json"))
        rules = try Fixture.rules("signatures.tsv")
        movedRules = try Fixture.rules("signatures-moved.tsv")
    }

    /// What a relocation of `/work/AppA` to `/work/AppB` replaces.
    private func mapping() throws -> PathMapping {
        let beside = BytePattern.Siblings(ofOld: [bytes("Shared")], ofNew: [bytes("Shared")])
        return try PathMapping(
            pairs: [.init(old: "/work/AppA", new: "/work/AppB", siblings: beside)]
                + PathMapping.packageIdentityPairs(oldFolder: "AppA", newFolder: "AppB", siblings: beside),
            oldFolder: "AppA", newFolder: "AppB")
    }

    /// A build folder's records with the reference manifest and these rules, not yet relocated.
    private func makeBuildData(in folder: String, rules: [Fixture.Rule]) throws -> String {
        let buildData = folder + "/XCBuildData"
        let description = buildData + "/0123456789abcdef0123456789abcdef.xcbuilddata"
        try makeFolder(description)
        try FileManager.default.copyItem(
            atPath: try Fixture.path("manifest.json"), toPath: description + "/manifest.json")
        try makeBuildDatabase(at: buildData + "/build.db", rules: rules)
        return buildData
    }

    @Test("The signature of a command is computed as llbuild computes it")
    func commandSignatures() throws {
        let stored = Dictionary(uniqueKeysWithValues: rules.map { ($0.name, $0.signature) })
        var checked: [String: Int] = [:]
        for command in manifest.commands {
            let signature = try #require(stored["C" + command.name], "Nothing stored for \(command.name)")
            let expected: UInt64
            switch command.tool {
            case "phony":
                expected = command.externalSignature()
            case "shell":
                expected = LLVMHash.combine(command.externalSignature(), bytes(try #require(command.signature)))
            case "stale-file-removal":
                expected = LLVMHash.combine(0, bytes(command.name))
            default:
                Issue.record("The manifest has a command of the tool \(command.tool)")
                continue
            }
            #expect(signature == expected, "\(command.tool): \(command.name)")
            checked[command.tool, default: 0] += 1
        }
        #expect(checked == ["phony": 33, "shell": 2, "stale-file-removal": 1])
        // LLVM's hash takes another way at each of these lengths of a name.
        let lengths = Set(manifest.commands.map(\.name.utf8.count))
        #expect(lengths.isSuperset(of: [1, 2, 3, 4, 7, 8, 9, 16, 17, 32, 33, 64, 65, 128, 129, 400]))
    }

    @Test("The signature of a node is computed as llbuild computes it")
    func nodeSignatures() throws {
        let nodes = rules.filter { $0.key.first == UInt8(ascii: "N") }
        #expect(nodes.count == 44)
        for node in nodes {
            #expect(manifest.nodeSignature(String(node.name.dropFirst())) == node.signature, "\(node.name)")
        }
        // A file that nothing produces is signed like every other such file, wherever it is.
        let inputs = nodes.filter { $0.name.hasSuffix(".c") || $0.name.hasSuffix(".h") }
        #expect(inputs.count == 5)
        #expect(Set(inputs.map(\.signature)).count == 1)
    }

    @Test("The manifest for the old paths is the one for the new paths, turned back")
    func manifestTurnedBack() throws {
        let mapping = try mapping()
        let moved = manifest.mapped { mapping.replacing(in: $0) }
        let stored = Dictionary(uniqueKeysWithValues: movedRules.map { ($0.name, $0.signature) })
        for command in moved.commands where command.tool == "phony" {
            #expect(stored["C" + command.name] == command.externalSignature(), "\(command.name)")
        }
        for node in movedRules where node.key.first == UInt8(ascii: "N") {
            #expect(moved.nodeSignature(String(node.name.dropFirst())) == node.signature, "\(node.name)")
        }
        let back = moved.mapped { mapping.reversing(in: $0) }
        #expect(back.commands.map(\.name) == manifest.commands.map(\.name))
        #expect(back.commands.map(\.inputs) == manifest.commands.map(\.inputs))
        #expect(back.commands.map(\.arguments) == manifest.commands.map(\.arguments))
        #expect(back.producers == manifest.producers)
    }

    @Test("A relocated database is the one llbuild writes for a build at the new place")
    func relocatesTheDatabase() throws {
        try withScratchFolder { folder in
            let buildData = try makeBuildData(in: folder, rules: rules)
            let mapping = try mapping()
            let tally = Tally()
            Relocator.patchTree(at: folder, mapping: mapping, tally: tally)
            #expect(tally.notes == [])
            #expect(tally["databases"] == 1)
            #expect(tally["patchedFiles"] == 2)

            let outcome = try SignatureRelocator.relocate(buildData: buildData, mapping: mapping)
            #expect(outcome.unexplained.isEmpty)
            // As many as differ between the two builds.
            #expect(outcome.rewritten == 47)

            let relocated = try buildRules(in: buildData + "/build.db")
            #expect(relocated.map(\.name) == movedRules.map(\.name))
            for (rule, expected) in zip(relocated, movedRules) {
                #expect(rule.signature == expected.signature, "\(rule.name)")
                if rule.key != treeRule && rule.key != treeNode {
                    #expect(rule.value == expected.value, "\(rule.name)")
                }
            }
            // Nothing is left of the old checkout, and the package beside it is where it was.
            let file = try contents(of: buildData + "/build.db")
            #expect(!file.contains(bytes("/work/AppA/")))
            #expect(!file.contains(bytes("PACKAGE-TARGET:AppA>")))
            #expect(file.contains(bytes("/work/AppAShared/Sources/Shared/shared.c")))
            #expect(file.contains(bytes("PACKAGE-TARGET:AppAShared")))

            // Asked again, nothing is written: the signatures are no longer those of the old paths.
            let again = try SignatureRelocator.relocate(buildData: buildData, mapping: mapping)
            #expect(again.rewritten == 0)
            #expect(try buildRules(in: buildData + "/build.db") == relocated)
        }
    }

    @Test("What llbuild stores for a directory it reads begins with a hash of the path, and is kept")
    func directoryValues() throws {
        // A value is not compared with anything llbuild computes from the manifest. It is
        // computed again when something below the directory changed, and then it is another
        // value at either place. So the one of the old path stays.
        let old = try #require(rules.first { $0.name == "N/work/AppA/Sources/Tool/" })
        let new = try #require(movedRules.first { $0.key == treeNode })
        #expect(old.signature == new.signature)
        #expect(old.value != new.value)
        // The kind of value, and for a directory that does not exist: the path with the value of its listing.
        func value(_ path: String) -> [UInt8] {
            let hash = LLVMHash.combine(LLVMHash.hash(path), hashOfString: LLVMHash.hash([0x03]))
            return [0x05] + (0..<8).map { UInt8(truncatingIfNeeded: hash >> ($0 * 8)) }
        }
        #expect(old.value == value("/work/AppA/Sources/Tool"))
        #expect(new.value == value("/work/AppB/Sources/Tool"))

        try withScratchFolder { folder in
            let buildData = try makeBuildData(in: folder, rules: rules)
            let mapping = try mapping()
            Relocator.patchTree(at: folder, mapping: mapping, tally: Tally())
            _ = try SignatureRelocator.relocate(buildData: buildData, mapping: mapping)
            let relocated = try buildRules(in: buildData + "/build.db")
            #expect(relocated.first { $0.key == treeNode }?.value == old.value)
            #expect(relocated.first { $0.key == treeRule }?.value == old.value)
        }
    }

    @Test("A signature that nothing explains stays, and its rule is counted")
    func unexplainedSignatures() throws {
        try withScratchFolder { folder in
            var rules = rules
            func index(_ name: String) throws -> Int { try #require(rules.firstIndex { $0.name == name }) }
            // A command and a node the plan knows, signed in a way that is not known here…
            let compile = try #require(rules.firstIndex { $0.name.contains(":CompileC ") })
            let product = try index("N/work/AppA/.build/out/Products/Debug/Tool")
            rules[compile].signature &+= 1
            rules[product].signature &+= 1
            // …and what an earlier state of the project left behind, which nothing asks for any more.
            rules.append(.init(key: bytes("N/work/AppA/.build/out/gone.o"), signature: 12345, value: [0x08]))
            rules.append(.init(key: bytes("CGate target-Gone-PACKAGE-TARGET:AppA"), signature: 67890, value: [0x0a]))

            let buildData = try makeBuildData(in: folder, rules: rules)
            let mapping = try mapping()
            Relocator.patchTree(at: folder, mapping: mapping, tally: Tally())
            let outcome = try SignatureRelocator.relocate(buildData: buildData, mapping: mapping)
            #expect(outcome.unexplained == ["shell": 1, "(node)": 1])
            #expect(outcome.rewritten == 45)

            let relocated = try buildRules(in: buildData + "/build.db")
            let stored = Dictionary(uniqueKeysWithValues: relocated.map { ($0.name, $0.signature) })
            #expect(stored[mapping.replacing(in: rules[compile].name)] == rules[compile].signature)
            #expect(stored["N/work/AppB/.build/out/Products/Debug/Tool"] == rules[product].signature)
            #expect(stored["N/work/AppB/.build/out/gone.o"] == 12345)
            #expect(stored["CGate target-Gone-PACKAGE-TARGET:AppB"] == 67890)
        }
    }

    @Test("A folder without a database has no signatures to recompute")
    func noDatabase() throws {
        try withScratchFolder { folder in
            let outcome = try SignatureRelocator.relocate(buildData: folder, mapping: try mapping())
            #expect(outcome.rewritten == 0)
            #expect(outcome.unexplained.isEmpty)
        }
    }
}
