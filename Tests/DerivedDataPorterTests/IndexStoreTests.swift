import CryptoKit
import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Index store")
struct IndexStoreTests {
    /// A unit as the compilers write it, as far as it matters here: bytes that are no text, and
    /// its paths back to back.
    private func unit(_ paths: [String]) -> [UInt8] {
        [0x49, 0x44, 0x58, 0x55, 0x00, 0x05, 0x01] + bytes(paths.joined()) + [0x00, 0xff, 0x00]
    }

    private func inode(_ path: String) throws -> UInt64 { try FileState(path).inode }

    @Test("A unit gets the name of its output path at the new place")
    func renamesUnits() throws {
        try withScratchFolder { folder in
            let old = folder + "/AppA"
            let new = folder + "/AppB"
            let units = new + "/.build/index/store/v5/units"
            try makeFolder(units)
            let mapping = try PathMapping(pairs: [.init(old: old, new: new)])
            func name(_ output: String) -> String { IndexStoreRelocator.unitName(forOutputPath: output) }

            // The files are patched already: new paths inside, names of the old paths.
            let object = "/.build/out/main.o"
            try write(unit([new, new + object, new + "/Sources/main.c"]), to: units + "/" + name(old + object))
            // What Xcode builds is named after a path below the build folder that is the same anywhere.
            try write(
                unit([new, "/Tool/Objects/main.o", new + "/Sources/main.c"]),
                to: units + "/" + name("/Tool/Objects/main.o"))
            // A unit that is not named after the path in it.
            try write(unit([new, new + "/.build/out/odd.o"]), to: units + "/odd.o-1A2B3C4D5E6F")
            // What names no moved path at all, and what is no unit.
            try write(unit(["/usr/lib/other.o"]), to: units + "/other.o-1A2B3C4D5E6F")
            try write(unit([new + "/x"]), to: units + "/nodash")
            // A folder of that name elsewhere is no store, and is left alone.
            try makeFolder(new + "/.build/units/keep")

            let listing = TreeListing(root: new + "/.build")
            let outcome = IndexStoreRelocator.relocate(root: new + "/.build", mapping: mapping, listing: listing)
            expectCurrent(listing, root: new + "/.build")
            #expect(outcome.renamedUnits == 1)
            #expect(outcome.linkedUnits == 0)
            // The one that names a moved path under a name that is not the one of its path.
            #expect(outcome.unexplainedUnits == 1)
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: units).sorted()
                    == [
                        name(new + object), name("/Tool/Objects/main.o"), "nodash", "odd.o-1A2B3C4D5E6F",
                        "other.o-1A2B3C4D5E6F",
                    ].sorted())
            #expect(
                try contents(of: units + "/" + name(new + object))
                    == unit([new, new + object, new + "/Sources/main.c"]))

            // Asked again, every unit has the name of its path.
            let again = IndexStoreRelocator.relocate(root: new + "/.build", mapping: mapping)
            #expect(again.renamedUnits == 0)
        }
    }

    @Test("Once cancelled, the units not yet begun keep their names")
    func stopsWhenCancelled() throws {
        try withScratchFolder { folder in
            let old = folder + "/AppA"
            let new = folder + "/AppB"
            let units = new + "/.build/index/store/v5/units"
            try makeFolder(units)
            let mapping = try PathMapping(pairs: [.init(old: old, new: new)])
            let object = "/.build/out/main.o"
            let oldName = IndexStoreRelocator.unitName(forOutputPath: old + object)
            try write(unit([new, new + object]), to: units + "/" + oldName)

            let outcome = IndexStoreRelocator.relocate(
                root: new + "/.build", mapping: mapping, isCancelled: { true })
            #expect(outcome.renamedUnits == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: units) == [oldName])
        }
    }

    @Test("The unit of a module is found under its old name as well, and under the one a link leads to")
    func linksModuleUnits() throws {
        try withScratchFolder { folder in
            let old = folder + "/AppA"
            let new = folder + "/AppB"
            let units = new + "/.build/index/store/v5/units"
            let modules = new + "/.build/out/ExplicitPrecompiledModules"
            try makeFolder(units)
            try makeFolder(modules)
            let mapping = try PathMapping(pairs: [.init(old: old, new: new)])
            func name(_ output: String) -> String { IndexStoreRelocator.unitName(forOutputPath: output) }

            let plain = "/.build/out/ExplicitPrecompiledModules/Plain-AAAA.pcm"
            try write(unit([new, new + plain]), to: units + "/" + name(old + plain))
            // A module that was given another name: its old name is a link to it.
            let renamed = "/.build/out/ExplicitPrecompiledModules/Tool-BBBB.pcm"
            try write([1, 2, 3], to: modules + "/Tool-CCCC.pcm")
            try FileManager.default.createSymbolicLink(atPath: new + renamed, withDestinationPath: "Tool-CCCC.pcm")
            try write(unit([new, new + renamed]), to: units + "/" + name(old + renamed))

            let listing = TreeListing(root: new + "/.build")
            let outcome = IndexStoreRelocator.relocate(root: new + "/.build", mapping: mapping, listing: listing)
            expectCurrent(listing, root: new + "/.build")
            #expect(outcome.renamedUnits == 2)
            // The new name of each, and the name of what the link leads to.
            #expect(outcome.linkedUnits == 3)
            let listed = try FileManager.default.contentsOfDirectory(atPath: units).sorted()
            let target = "/.build/out/ExplicitPrecompiledModules/Tool-CCCC.pcm"
            #expect(
                listed
                    == [
                        name(old + plain), name(new + plain), name(old + renamed), name(new + renamed),
                        name(new + target),
                    ].sorted())
            #expect(try inode(units + "/" + name(old + plain)) == inode(units + "/" + name(new + plain)))
            #expect(try inode(units + "/" + name(old + renamed)) == inode(units + "/" + name(new + target)))
        }
    }

    @Test("A unit that an earlier stay at the new place left gives way to the one of the last build")
    func replacesOlderUnits() throws {
        try withScratchFolder { folder in
            let old = folder + "/AppA"
            let new = folder + "/AppB"
            let units = new + "/.build/index/store/v5/units"
            let modules = "/.build/out/ExplicitPrecompiledModules/"
            try makeFolder(units)
            let mapping = try PathMapping(pairs: [.init(old: old, new: new)])
            func path(_ output: String) -> String {
                units + "/" + IndexStoreRelocator.unitName(forOutputPath: output)
            }

            // Units come in the order of the file system, so there are some for each order.
            let names = (1...8).map { "Tool\($0)" }
            for name in names {
                // The module has had a first name, which is a link now, and one that it was compiled
                // under again. At the new place it has the third.
                let (first, second, third) = (
                    modules + name + "-1.pcm", modules + name + "-2.pcm", modules + name + "-3.pcm"
                )
                try write([1, 2, 3], to: new + third)
                for (link, target) in [(first, second), (second, third)] {
                    try FileManager.default.createSymbolicLink(
                        atPath: new + link, withDestinationPath: (target as NSString).lastPathComponent)
                }
                try write(unit([new, new + first, "/before"]), to: path(old + first))
                try write(unit([new, new + second, "/last"]), to: path(old + second))
                for output in [first, second, third] {
                    try write(unit([new, "/left/" + name + "-9.pcm"]), to: path(new + output))
                }
            }

            let listing = TreeListing(root: new + "/.build")
            _ = IndexStoreRelocator.relocate(root: new + "/.build", mapping: mapping, listing: listing)
            expectCurrent(listing, root: new + "/.build")
            for name in names {
                #expect(
                    try inode(path(new + modules + name + "-1.pcm")) == inode(path(old + modules + name + "-1.pcm")))
                for number in 2...3 {
                    #expect(
                        try inode(path(new + modules + name + "-\(number).pcm"))
                            == inode(path(old + modules + name + "-2.pcm")))
                }
            }
        }
    }

    @Test("The caches that cannot be patched are removed, and only those")
    func dropsCaches() throws {
        try withScratchFolder { folder in
            let root = folder + "/build"
            let beside = BytePattern.Siblings(ofOld: [bytes("Shared")], ofNew: [bytes("Shared")])
            let mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB", siblings: beside)])
            func make(_ path: String, _ text: String = "x") throws {
                try makeFolder((root + path as NSString).deletingLastPathComponent)
                try write(text, to: root + path)
            }
            // The database of an index is kept by version, with a folder per process that wrote it.
            try make("/index/db/v13/p100/data.mdb")
            try make("/index/db/v13/p100/lock.mdb")
            try make("/index/db/v13/saved/data.mdb")
            try make("/index/db/keep.txt")
            try make("/elsewhere/data.mdb")
            // What compilers built on demand: every Clang module, and a Swift module that names a moved path.
            try make("/ModuleCache.noindex/3ABC/Foo-1.pcm")
            try make("/ModuleCache.noindex/3ABC/Foo-1.pcm.timestamp")
            try make("/ModuleCache.noindex/3ABC/modules.idx")
            try make("/ModuleCache.noindex/4DEF/Bar-2.pcm")
            try make("/ModuleCache.noindex/Mine-5.swiftmodule", "interface of /work/AppA/Sources/Mine")
            try make(
                "/ModuleCache.noindex/Swift-6.swiftmodule", "interface of /sdk/usr/lib/swift, beside /work/AppAShared")
            try make("/nested/ModuleCache/7GHI/Baz-3.pcm")
            // A module the build system asked for by name stays; it is patched.
            try make("/out/ExplicitPrecompiledModules/Foo-1.pcm")
            try make("/out/Tool.swiftmodule", "built from /work/AppA")

            let listing = TreeListing(root: root)
            let outcome = IndexStoreRelocator.dropCaches(root: root, mapping: mapping, listing: listing)
            expectCurrent(listing, root: root)
            #expect(outcome.removedDatabases == 1)
            #expect(outcome.removedCachedModules == 4)
            #expect(outcome.keptCachedModules == 1)
            let left = TreeListing(root: root).files.map { String($0.dropFirst(root.count)) }.sorted()
            #expect(
                left == [
                    "/ModuleCache.noindex/3ABC/modules.idx", "/ModuleCache.noindex/Swift-6.swiftmodule",
                    "/elsewhere/data.mdb", "/index/db/keep.txt", "/out/ExplicitPrecompiledModules/Foo-1.pcm",
                    "/out/Tool.swiftmodule",
                ])
            // A folder of a cache that is empty now is gone, the cache itself stays.
            #expect(!exists(root + "/ModuleCache.noindex/4DEF"))
            #expect(!exists(root + "/nested/ModuleCache/7GHI"))
            #expect(exists(root + "/nested/ModuleCache"))
            #expect(!exists(root + "/index/db/v13"))
        }
    }

    @Test("A database that cannot be removed stays in the listing")
    func keepsUndeletableDatabaseListed() throws {
        try withScratchFolder { folder in
            let root = folder + "/build"
            let mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB")])
            let locked = root + "/index/db/v13/p100"
            try makeFolder(locked)
            try write("keyed by /work/AppA", to: locked + "/data.mdb")
            // Without write permission on its folder, the files in it cannot be removed.
            chmod(locked, 0o555)
            defer { chmod(locked, 0o755) }

            let listing = TreeListing(root: root)
            let outcome = IndexStoreRelocator.dropCaches(root: root, mapping: mapping, listing: listing)
            #expect(outcome.removedDatabases == 0)
            #expect(exists(locked + "/data.mdb"))
            #expect(listing.files.contains(locked + "/data.mdb"))
            expectCurrent(listing, root: root)
        }
    }
}

@Suite("Records of compiled plugins")
struct PluginRecordTests {
    /// The hash SwiftPM keeps beside a compiled plugin: the command line as Swift prints a list
    /// of strings, the environment in the order of its names, and the sources.
    private func inputHash(commandLine: [String], environment: [String: String], sources: [String]) -> String {
        var input = commandLine.description
        for key in environment.keys.sorted() { input += "\(key)=\(environment[key] ?? "")\n" }
        input += sources.joined()
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func record(commandLine: [String], environment: [String: String], hash: String) throws -> [UInt8] {
        let object: [String: Any] = ["commandLine": commandLine, "environment": environment, "inputHash": hash]
        return Array(
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
    }

    @Test("A record gets the hash SwiftPM computes at the new place")
    func rehashes() throws {
        try withScratchFolder { folder in
            let old = folder + "/AppA"
            let new = folder + "/AppB"
            let mapping = try PathMapping(pairs: [.init(old: old, new: new)])
            // The plugin's sources are in both checkouts; one of them names the checkout it is in.
            func sources(_ checkout: String) -> [String] { ["import PackagePlugin\n", "let home = \"\(checkout)\"\n"] }
            for checkout in [old, new] {
                try makeFolder(checkout + "/Plugins/Gen")
                try write(sources(checkout)[0], to: checkout + "/Plugins/Gen/plugin.swift")
                try write(sources(checkout)[1], to: checkout + "/Plugins/Gen/home.swift")
            }
            func commandLine(_ checkout: String) -> [String] {
                let cache = checkout + "/.build/plugins/cache"
                return [
                    "/usr/bin/swiftc", "-I", checkout + "/.build/lib", "-serialize-diagnostics-path",
                    cache + "/Gen.dia",
                    "-parse-as-library", checkout + "/Plugins/Gen/plugin.swift", checkout + "/Plugins/Gen/home.swift",
                    "-o", cache + "/Gen",
                ]
            }
            func environment(_ checkout: String) -> [String: String] { ["PATH": "/usr/bin:/bin", "PWD": checkout] }
            func hash(_ checkout: String) -> String {
                inputHash(
                    commandLine: commandLine(checkout), environment: environment(checkout), sources: sources(checkout))
            }
            #expect(hash(old) != hash(new))

            // The build folder is a copy of the old one: every record names the old checkout.
            let caches =
                [new + "/.build/plugins/cache", new + "/.build/Build/Products/PluginExecutables"]
                + [new + "/.build/DerivedData/Build/Products/PluginExecutables"]
            for cache in caches {
                try makeFolder(cache)
                try write(
                    try record(commandLine: commandLine(old), environment: environment(old), hash: hash(old)),
                    to: cache + "/Gen-state.json")
            }
            // A record with a hash of something else, and one that cannot be read.
            let other = String(repeating: "7", count: 64)
            try write(
                try record(commandLine: commandLine(old), environment: environment(old), hash: other),
                to: caches[0] + "/Other-state.json")
            try write("no record", to: caches[0] + "/Broken-state.json")
            try write("no record", to: caches[0] + "/ignored.json")
            try setModificationTime(of: caches[0] + "/Gen-state.json", seconds: 1_700_000_000)

            Relocator.patchTree(at: new + "/.build", mapping: mapping, tally: Tally())
            let before = try FileState(caches[0] + "/Gen-state.json")
            let outcome = PluginRecord.relocate(root: new + "/.build", mapping: mapping)
            #expect(outcome.rewritten == 3)
            #expect(outcome.unexplained == 2)
            for cache in caches {
                #expect(
                    try contents(of: cache + "/Gen-state.json")
                        == record(commandLine: commandLine(new), environment: environment(new), hash: hash(new)))
            }
            #expect(
                try contents(of: caches[0] + "/Other-state.json")
                    == record(commandLine: commandLine(new), environment: environment(new), hash: other))
            #expect(try FileState(caches[0] + "/Gen-state.json").modified == before.modified)

            // Asked again, the hash is the one of the new paths, and nothing is written.
            let again = PluginRecord.relocate(root: new + "/.build", mapping: mapping)
            #expect(again.rewritten == 0)
            #expect(again.unexplained == 5)
        }
    }
}
