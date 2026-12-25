import Foundation
import Testing

@testable import DerivedDataPorter

/// Precompiled modules get their new names in a folder that was at the same place before, so that
/// some of the names are there already.
@Suite("New names of precompiled modules")
struct ModuleRenamerTests {
    /// The folder that a build keeps its modules in. A module goes by its file name without `.pcm`.
    private struct Modules {
        let root: String

        func path(_ name: String) -> String { root + "/out/SDKExplicitPrecompiledModules/" + name + ".pcm" }

        /// Writes a module that a build compiled at some second.
        @discardableResult
        func write(_ name: String, _ contents: String, at second: Int) throws -> FileState {
            try DerivedDataPorterTests.write(contents, to: path(name))
            try setModificationTime(of: path(name), seconds: second)
            return try FileState(path(name))
        }

        /// Leaves a name as an earlier move leaves it.
        func link(_ name: String, to other: String) throws {
            try FileManager.default.createSymbolicLink(atPath: path(name), withDestinationPath: other + ".pcm")
        }

        /// The name a link leads to, or nil for a file.
        func target(of name: String) -> String? {
            (try? FileManager.default.destinationOfSymbolicLink(atPath: path(name))).map {
                ($0 as NSString).deletingPathExtension
            }
        }

        func contents(of name: String) throws -> String { text(try DerivedDataPorterTests.contents(of: path(name))) }

        func isThere(_ name: String) -> Bool { exists(path(name)) }

        func pairs(_ names: [(String, String)]) -> [(old: String, new: String)] {
            names.map { (path($0.0), path($0.1)) }
        }

        /// Renames the modules of one target after the other, and lets the listing know.
        @discardableResult
        func rename(_ targets: [[(String, String)]], stayingNames: [String] = []) throws -> (
            results: [Bool], count: Int
        ) {
            let listing = TreeListing(root: root)
            let names = targets.joined().map { path($0.0) } + stayingNames.map(path)
            let renamer = ModuleRelocator.Renamer(root: root, oldNames: Set(names))
            let results = targets.map { renamer.rename(pairs($0)) }
            renamer.finish()
            listing.update(renamedFiles: renamer.moved, removed: renamer.removed, addedSymlinks: renamer.linked)
            expectCurrent(listing, root: root)
            return (results, renamer.count)
        }
    }

    @Test("An older module that has the new name already gives way to the one the old build used")
    func replacesOlderModule() throws {
        try withScratchFolder { root in
            let modules = Modules(root: root)
            try modules.write("zlib-NEW", "left from an earlier stay", at: 1000)
            let used = try modules.write("zlib-OLD", "of the old build", at: 2000)
            let importer = try modules.write("CZlib-OLD", "imports zlib-OLD", at: 2001)

            let done = try modules.rename([[("zlib-OLD", "zlib-NEW"), ("CZlib-OLD", "CZlib-NEW")]])
            #expect(done.results == [true])
            #expect(done.count == 2)
            // It is the same file with the same size and time: the compiler holds the size against
            // the one its importers recorded, and the driver the time against theirs.
            #expect(try FileState(modules.path("zlib-NEW")) == used)
            #expect(try FileState(modules.path("CZlib-NEW")) == importer)
            #expect(modules.target(of: "zlib-OLD") == "zlib-NEW")
            #expect(modules.target(of: "CZlib-OLD") == "CZlib-NEW")
        }
    }

    @Test("A new name that is a link to another module becomes the module the old build used")
    func replacesLinkIntoChain() throws {
        try withScratchFolder { root in
            let modules = Modules(root: root)
            // The names of three places that an older module went through.
            try modules.write("zlib-FIRST", "older", at: 1000)
            try modules.link("zlib-SECOND", to: "zlib-FIRST")
            try modules.link("zlib-NEW", to: "zlib-SECOND")
            let used = try modules.write("zlib-OLD", "of the old build", at: 2000)

            #expect(try modules.rename([[("zlib-OLD", "zlib-NEW")]]).results == [true])
            #expect(try FileState(modules.path("zlib-NEW")) == used)
            #expect(modules.target(of: "zlib-OLD") == "zlib-NEW")
            // What another name led to, it still leads to.
            #expect(try modules.contents(of: "zlib-SECOND") == "older")
        }
    }

    @Test("A new name that is a link to the renamed module becomes the module, and no link goes in a circle")
    func returnsToFormerName() throws {
        try withScratchFolder { root in
            let modules = Modules(root: root)
            let used = try modules.write("zlib-OLD", "of the old build", at: 2000)
            // The folder was at the new place first, then at more places than the system follows links.
            let names = ["zlib-NEW"] + (1...40).map { "zlib-\($0)" } + ["zlib-OLD"]
            for (name, next) in zip(names, names.dropFirst()) { try modules.link(name, to: next) }

            // One target was left alone since the folder was at place 1, another was built at the last one.
            let done = try modules.rename([[("zlib-1", "zlib-NEW")], [("zlib-OLD", "zlib-NEW")]])
            #expect(done.results == [true, true])
            #expect(done.count == 1)
            // A build that compiles the module again puts a new file under this name, and all
            // others have to lead to that one.
            #expect(try FileState(modules.path("zlib-NEW")) == used)
            #expect(modules.target(of: "zlib-OLD") == "zlib-NEW")
            #expect(try modules.contents(of: "zlib-40") == "of the old build")
        }
    }

    @Test("The new name of one module can be the old name of another, whichever target comes first")
    func namesThatTouch() throws {
        let first = [("zlib-A", "zlib-B")]
        let second = [("zlib-B", "zlib-C")]
        for targets in [[first, second], [second, first], [first + second], [second + first]] {
            try withScratchFolder { root in
                let modules = Modules(root: root)
                try modules.write("zlib-A", "one", at: 1000)
                try modules.write("zlib-B", "the other", at: 2000)
                let done = try modules.rename(targets)
                #expect(!done.results.contains(false))
                #expect(done.count == 2)
                #expect(try modules.contents(of: "zlib-B") == "one")
                #expect(try modules.contents(of: "zlib-C") == "the other")
                #expect(modules.target(of: "zlib-A") == "zlib-B")
            }
        }
    }

    @Test("Two modules can swap their names")
    func swapsNames() throws {
        try withScratchFolder { root in
            let modules = Modules(root: root)
            try modules.write("zlib-A", "one", at: 1000)
            try modules.write("zlib-B", "the other", at: 2000)
            #expect(try modules.rename([[("zlib-A", "zlib-B")], [("zlib-B", "zlib-A")]]).results == [true, true])
            #expect(try modules.contents(of: "zlib-A") == "the other")
            #expect(try modules.contents(of: "zlib-B") == "one")
        }
    }

    @Test("A module with two new names is one file under both")
    func secondNewName() throws {
        try withScratchFolder { root in
            let modules = Modules(root: root)
            let used = try modules.write("zlib-A", "of the old build", at: 2000)
            try modules.write("zlib-C", "left from an earlier stay", at: 1000)
            #expect(try modules.rename([[("zlib-A", "zlib-B")], [("zlib-A", "zlib-C")]]).results == [true, true])
            #expect(try FileState(modules.path("zlib-B")) == used)
            #expect(modules.target(of: "zlib-C") == "zlib-B")
        }
    }

    @Test("Of two modules the old build used for one new name none stays, unless the compiler takes them for the same")
    func disagreeingTargets() throws {
        let first = [("zlib-A", "zlib-NEW")]
        let second = [("zlib-B", "zlib-NEW")]
        for (targets, contents) in [
            ([first, second], ["older", "a newer one"]), ([second, first], ["older", "a newer one"]),
            ([first, second], ["older", "newer"]), ([second, first], ["older", "newer"]),
        ] {
            try withScratchFolder { root in
                let modules = Modules(root: root)
                try modules.write("zlib-A", contents[0], at: 1000)
                try modules.write("zlib-B", contents[1], at: 2000)
                #expect(try modules.rename(targets).results == [true, true])
                let isSameSize = contents[0].count == contents[1].count
                #expect(modules.isThere("zlib-NEW") == isSameSize)
                if isSameSize { #expect(try modules.contents(of: "zlib-NEW") == "newer") }
            }
        }
    }

    @Test("The same holds if one of the targets has the new name already or was left alone")
    func disagreesWithTargetThatStays() throws {
        // The names by which that target finds its module, the first link to the file. At the new
        // place the driver asks for the new name, whichever of them the target had.
        for chain in [
            ["zlib-NEW"], ["zlib-NEW", "zlib-LAST"], ["zlib-FIRST", "zlib-NEW"],
            ["zlib-FIRST", "zlib-NEW", "zlib-LAST"],
        ] {
            try withScratchFolder { root in
                let modules = Modules(root: root)
                try modules.write(chain[chain.count - 1], "older, and longer", at: 1000)
                for (name, next) in zip(chain, chain.dropFirst()) { try modules.link(name, to: next) }
                try modules.write("zlib-OLD", "newer", at: 2000)
                #expect(try modules.rename([[("zlib-OLD", "zlib-NEW")]], stayingNames: [chain[0]]).results == [true])
                #expect(!modules.isThere("zlib-NEW"))
            }
        }
    }

    @Test("A replaced module that is newer makes the build compile the module again")
    func replacesNewerModule() throws {
        for (left, staysAway) in [("newer, and longer", true), ("newer", false)] {
            try withScratchFolder { root in
                let modules = Modules(root: root)
                try modules.write("zlib-NEW", left, at: 3000)
                try modules.write("zlib-OLD", "older", at: 2000)
                #expect(try modules.rename([[("zlib-OLD", "zlib-NEW")]]).results == [true])
                // The driver goes by time. It would not notice that an importer of the newer one,
                // which is newer as well, does not match the older one.
                #expect(modules.isThere("zlib-NEW") != staysAway)
            }
        }
    }

    @Test("A module that is gone fails its target, and nothing else is taken for it")
    func missingModule() throws {
        try withScratchFolder { root in
            let modules = Modules(root: root)
            try modules.write("zlib-NEW", "left from an earlier stay", at: 1000)
            try modules.write("CZlib-OLD", "imports zlib-OLD", at: 2001)
            let done = try modules.rename([
                [("zlib-OLD", "zlib-NEW"), ("CZlib-OLD", "CZlib-NEW")], [("CZlib-OLD", "CZlib-NEW")],
            ])
            #expect(done.results == [false, true])
            #expect(!modules.isThere("zlib-NEW"))
            #expect(modules.isThere("CZlib-NEW"))
        }
    }

    /// SplitMix64, so that a case that fails can be run again.
    private struct Generator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    @Test("Whatever is there, the new name leads to what every target was compiled with, or to nothing")
    func anyCombination() throws {
        for seed in 1...400 {
            var random = Generator(state: UInt64(seed))
            try withScratchFolder { root in
                let modules = Modules(root: root)
                try modules.write("CZlib-1", "another module", at: 1000)
                // The names of a module at five places. The folder is at the first again.
                let names = (1...5).map { "zlib-\($0)" }
                for name in names {
                    switch Int.random(in: 0..<5, using: &random) {
                    case 0: break
                    case 1, 2:
                        let contents = String(repeating: "x", count: Int.random(in: 1...2, using: &random))
                        try modules.write(name, contents, at: Int.random(in: 1000...1002, using: &random))
                    default: try modules.link(name, to: names[Int.random(in: 0..<5, using: &random)])
                    }
                }
                func file(_ name: String) throws -> FileState? {
                    try ModuleRelocator.file(at: modules.path(name), below: root).map { try FileState($0.path) }
                }
                let before = try Dictionary(uniqueKeysWithValues: names.map { ($0, try file($0)) })
                let moving = names.dropFirst().shuffled(using: &random).prefix(Int.random(in: 1...3, using: &random))
                let staying = names.filter { _ in Int.random(in: 0..<4, using: &random) == 0 }
                try modules.rename(moving.map { [($0, names[0])] }, stayingNames: staying)

                var used = moving.compactMap { before[$0] ?? nil }
                let isMissing = used.isEmpty
                let left = before[names[0]] ?? nil
                // A target that stays was compiled with what the new name led to.
                if let left, staying.contains(where: { before[$0] == left }) { used.append(left) }
                let isDisputed = used.contains { $0.size != used[0].size }
                let isNewer = left.map { left in
                    used.contains { left.size != $0.size && left.modifiedSeconds > $0.modifiedSeconds }
                }
                if let after = try file(names[0]) {
                    #expect(!isMissing && !isDisputed && used.contains(after), "case \(seed)")
                } else {
                    // Only then is it compiled again.
                    #expect(isMissing || isDisputed || isNewer == true, "case \(seed)")
                }
            }
        }
    }

    @Test("A module that the compiler refused is removed")
    func refusedModule() throws {
        try withScratchFolder { root in
            let modules = Modules(root: root)
            try modules.write("zlib-OLD", "not what CZlib was compiled with", at: 1000)
            let renamer = ModuleRelocator.Renamer(root: root, oldNames: [modules.path("zlib-OLD")])
            #expect(renamer.rename(modules.pairs([("zlib-OLD", "zlib-NEW")])))
            // As the Swift compiler prints it for a terminal and for a file, and other lines beside it.
            let reason = "is out of date and needs to be rebuilt: module file has a different size than expected"
            let refused = ModuleRelocator.refusedModules(
                in: """
                    <unknown>:0: \u{1B}[1;31merror: \u{1B}[1;39mmodule file '\(modules.path("zlib-NEW"))' \(reason)
                    <unknown>:0: error: module file '/elsewhere/zlib-NEW.pcm' \(reason)
                    <unknown>:0: note: imported by module 'CZlib' in '\(modules.path("CZlib-NEW"))'
                    <unknown>:0: error: missing required module 'CZlib'
                    """)
            #expect(refused == [modules.path("zlib-NEW"), "/elsewhere/zlib-NEW.pcm"])
            renamer.refuse(refused)
            // The other module jobs of the step still have it.
            #expect(modules.isThere("zlib-NEW"))
            renamer.finish()
            #expect(!modules.isThere("zlib-NEW"))
            #expect(renamer.removed == [modules.path("zlib-NEW")])
        }
    }

    @Test("A path of a module map that is no compiled module is left as it is")
    func leavesOtherFiles() throws {
        try withScratchFolder { root in
            let names = ["checkouts/zip/module.modulemap", "checkouts/zip-2/module.modulemap"].map { root + "/" + $0 }
            // Modules outside the build folder belong to other builds as well.
            let shared = ["zlib-OLD", "zlib-NEW"].map { root + "-shared/" + $0 + ".pcm" }
            defer { try? FileManager.default.removeItem(atPath: root + "-shared") }
            for name in names + shared { try write(name, to: name) }
            let renamer = ModuleRelocator.Renamer(root: root, oldNames: [names[0], shared[0]])
            #expect(renamer.rename([(names[0], names[1])]))
            #expect(renamer.rename([(shared[0], shared[1])]))
            #expect(!renamer.rename([(shared[0], shared[1] + "-missing")]))
            for name in names + shared { #expect(text(try contents(of: name)) == name) }
            #expect(renamer.count == 0)
        }
    }
}
