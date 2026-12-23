import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Explicit module maps derived without the driver")
struct ModuleMapTests {
    private let sdk = "/Applications/Xcode.app/usr/lib/swift/Foundation.swiftmodule"
    private let old = "/work/B/ExplicitPrecompiledModules/Dispatch-1ABCDEFGHIJKLMNOPQRSTUVW.pcm"
    // A context hash is 24 or 25 characters long, so a path may change its length.
    private let new = "/work/B/ExplicitPrecompiledModules/Dispatch-2ABCDEFGHIJKLMNOPQRSTUVWX.pcm"
    private let moduleMap = "/work/B/include/module.modulemap"

    /// A map as the driver writes it: pretty-printed, with every "/" written as "\/".
    private func map(dispatch: String) -> Data {
        func escaped(_ path: String) -> String { path.replacingOccurrences(of: "/", with: "\\/") }
        return Data(
            """
            [
              {
                "isFramework" : true,
                "moduleName" : "Foundation",
                "modulePath" : "\(escaped(sdk))"
              },
              {
                "clangModuleMapPath" : "\(escaped(moduleMap))",
                "clangModulePath" : "\(escaped(dispatch))",
                "isFramework" : false,
                "moduleName" : "Dispatch"
              }
            ]
            """.utf8)
    }

    @Test("A map is the old one with the paths that driver runs for other targets found")
    func derives() throws {
        let known = ModuleRelocator.KnownPaths([
            ModuleRelocator.pathPairs(from: map(dispatch: old), to: map(dispatch: new))
        ])
        let derived = try #require(ModuleRelocator.derivedMap(from: map(dispatch: old), known: known))
        #expect(derived.map == map(dispatch: new))
        #expect(derived.renames.map { "\($0.old) \($0.new)" } == ["\(old) \(new)"])
    }

    @Test("A map that names a path no run found is left to the driver")
    func needsEveryPath() {
        let known = ModuleRelocator.KnownPaths([[(sdk, sdk), (old, new)]])
        #expect(ModuleRelocator.derivedMap(from: map(dispatch: old), known: known) == nil)
    }

    @Test("A path that two runs place differently is not trusted")
    func distrustsConflicts() {
        let other = new.replacingOccurrences(of: "-2", with: "-3")
        let known = ModuleRelocator.KnownPaths([
            [(sdk, sdk), (moduleMap, moduleMap), (old, new)], [(old, other)], [(old, new)],
        ])
        #expect(known[old] == nil)
        #expect(known[sdk] == sdk)
        #expect(ModuleRelocator.derivedMap(from: map(dispatch: old), known: known) == nil)
    }

    @Test("A map whose paths all stay is unchanged")
    func unchanged() throws {
        let known = ModuleRelocator.KnownPaths([[(sdk, sdk), (moduleMap, moduleMap), (old, old)]])
        let derived = try #require(ModuleRelocator.derivedMap(from: map(dispatch: old), known: known))
        #expect(derived.map == map(dispatch: old))
        #expect(derived.renames.isEmpty)
    }

    @Test("The driver plans the targets that need a job and few others that name every path")
    func coversPaths() {
        let driven = ModuleRelocator.drivenTargets(
            needingJob: [true, false, false, false, false, false],
            paths: [["a", "b"], ["a", "b", "c", "d"], ["c"], ["d", "e"], ["a"], nil])
        // The job and the missing map force 0 and 5; 1 names the most of what is left, 3 the rest.
        #expect(driven == [true, true, false, true, false, true])
    }

    @Test("A target that names no path is neither forced nor chosen")
    func skipsEmptyPaths() {
        let driven = ModuleRelocator.drivenTargets(needingJob: [false, false], paths: [[], ["a"]])
        #expect(driven == [false, true])
    }

    @Test("A source is looked for where the driver reads it, which may be the old checkout")
    func findsMissingSources() throws {
        let folder = FileManager.default.temporaryDirectory.path + "/ddporter-sources-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let present = folder + "/Present.swift", asBuilt = folder + "/AsBuilt.swift"
        for file in [present, asBuilt] { try Data().write(to: URL(fileURLWithPath: file)) }
        let gone = folder + "/Gone.swift", changed = folder + "/Changed.swift"

        #expect(ModuleRelocator.missingSource(of: [present], readingFrom: [:]) == nil)
        #expect(ModuleRelocator.missingSource(of: [present, gone, changed], readingFrom: [:]) == gone)
        // A file read from the old checkout instead counts as there if it is there.
        #expect(ModuleRelocator.missingSource(of: [changed], readingFrom: [changed: asBuilt]) == nil)
        #expect(ModuleRelocator.missingSource(of: [present], readingFrom: [present: gone]) == present)
    }

    @Test("Of many targets that share most of their paths, the first to name a path no other names is driven")
    func coversSharedPaths() {
        // Each map names the SDK modules and a few of its own: the first target names them all.
        let shared = Set((0..<300).map { "/sdk/Module\($0).pcm" })
        let paths: [Set<String>?] =
            [shared.union(["/own/0.pcm"])] + (1..<200).map { shared.union(["/own/\($0 % 50).pcm"]) }
        let driven = ModuleRelocator.drivenTargets(needingJob: Array(repeating: false, count: 200), paths: paths)
        #expect(driven.filter { $0 }.count == 50)
        #expect(driven.prefix(50).allSatisfy { $0 })
    }

    @Test("A source that a build tool plugin wrote is told apart from the checkout of a dependency")
    func pluginOutputs() {
        let plugin = "SwiftButler/destination/VersionGeneratorPlugin/GeneratedVersion.swift"
        #expect(ModuleRelocator.isPluginOutput("/scratch/plugins/outputs/swiftbutler/" + plugin))
        #expect(
            ModuleRelocator.isPluginOutput(
                "/dd/Build/Intermediates.noindex/BuildToolPluginIntermediates/swiftbutler.output/" + plugin))
        #expect(!ModuleRelocator.isPluginOutput("/scratch/checkouts/SwiftButler/Sources/SwiftButler/Debug.swift"))
        #expect(!ModuleRelocator.isPluginOutput("/work/App/Sources/plugins/main.swift"))
    }

    @Test("Of two targets with one old module the first gets its files, the second is in place if its own is the same")
    func claims() {
        // A program and the variant its tests import, each module file a copy of the other.
        let program = "/b/Program.build/Program.swiftmodule", tests = "/b/Program-testable.build/Program.swiftmodule"
        let module = bytes("module"), other = bytes("other module")
        var claims = ModuleRelocator.Claims()
        #expect(claims.claim([program, tests], for: module) == nil)
        #expect(claims.claim([tests, program], for: module) == true)
        #expect(claims.claim([tests, program], for: other) == false)
        // The files of another module are its own.
        #expect(claims.claim(["/b/Kit.build/Kit.swiftmodule"], for: other) == nil)
        #expect(claims.claim(["/b/Kit.build/Kit.swiftmodule"], for: module) == false)
    }

    @Test("The rules that hold the records of files are found in one pass, with those that hold a checksum after one")
    func recordHolders() {
        let record = [UInt8](repeating: 1, count: 24), other = [UInt8](repeating: 2, count: 24)
        let unknown = [UInt8](repeating: 3, count: 24)
        let none = [UInt8](repeating: 0, count: 32), checksum = [UInt8](repeating: 9, count: 32)
        let rules: [(id: Int64, key: [UInt8], value: [UInt8])] = [
            (1, bytes("Na"), [2] + record + none),
            // A task's value names several files, one of them twice.
            (2, bytes("Cb"), [5] + other + checksum + record + none + record + none),
            (3, bytes("Nc"), [2] + other + checksum),
            // No room after the record for a checksum: it cannot be told that there is none.
            (4, bytes("Nd"), [2] + other),
            (5, bytes("Ne"), [2] + none),
        ]
        let holders = ModuleRelocator.RecordHolders(of: [record, other, unknown, record], in: rules, scheduling: nil)
        #expect(holders.rules(holding: record) == [0, 1])
        #expect(holders.canCorrect(record))
        #expect(holders.rules(holding: other) == [1, 2, 3])
        #expect(!holders.canCorrect(other))
        #expect(holders.rules(holding: unknown).isEmpty)
        #expect(!holders.canCorrect(unknown))
        #expect(ModuleRelocator.RecordHolders(of: [], in: rules, scheduling: nil).rules(holding: record).isEmpty)
    }
}
