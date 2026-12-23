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
}
