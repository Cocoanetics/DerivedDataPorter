import CryptoKit
import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Seed scan index")
struct ScanIndexTests {
    @Test("Indexed negatives skip clones, while hits and changed files are scanned")
    func negatives() throws {
        try withScratchFolder { folder in
            let source = folder + "/source", clone = folder + "/cloned"
            try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
            try write("no paths here", to: source + "/absent")
            try write("/work/AppA/file", to: source + "/present")
            let pattern = BytePattern(old: bytes("/work/AppA"), new: bytes("/work/AppB"))
            let mapping = try PathMapping(pairs: [.init(old: "/work/AppA", new: "/work/AppB")])
            let index = ScanIndex.capture(root: source, patterns: mapping.bytePatterns)
            try Relocator.clone(from: source, to: clone)
            #expect(index.canSkip(file: clone + "/absent", root: clone, sourceRoot: source))
            #expect(!index.canSkip(file: clone + "/present", root: clone, sourceRoot: source))
            #expect(index.supports([pattern]))
            #expect(!index.supports([BytePattern(old: bytes("other"), new: bytes("newer"))]))
            let tally = Tally()
            Relocator.patchTree(at: clone, mapping: mapping, tally: tally, index: index, sourceRoot: source)
            #expect(tally["indexedFiles"] == 1)
            #expect(text(try contents(of: clone + "/present")) == "/work/AppB/file")
            try write("/work/AppA/new", to: source + "/absent")
            #expect(!index.canSkip(file: clone + "/absent", root: clone, sourceRoot: source))
        }
    }

    @Test("A published index is reused across destinations and missing indexes fall back")
    func publicAPI() throws {
        try withScratchFolder { folder in
            let source = folder + "/AppA", target = folder + "/AppB"
            let build = folder + "/BuildA"
            for path in [source, target, build] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
            try write(source + "/main.swift", to: build + "/paths")
            try write("nothing to relocate", to: build + "/absent")
            let indexed = try Relocation(
                oldWorktree: source, newWorktree: target,
                oldBuildFolder: build, newBuildFolder: folder + "/BuildB",
                alignsSourceTimes: false, refreshesModules: false)
            let indexURL = URL(fileURLWithPath: folder + "/index.json")
            try indexed.prepareIndex(at: indexURL)
            let report = try indexed.run(indexAt: indexURL)
            #expect(report.isComplete)
            #expect(report.indexedFiles == 1)
            #expect(text(try contents(of: folder + "/BuildB/paths")) == target + "/main.swift")
            let uncached = try Relocation(
                oldWorktree: source, newWorktree: target,
                oldBuildFolder: build, newBuildFolder: folder + "/BuildC",
                alignsSourceTimes: false, refreshesModules: false)
            let fallback = try uncached.run(indexAt: URL(fileURLWithPath: folder + "/missing.json"))
            #expect(fallback.isComplete)
            #expect(fallback.indexedFiles == 0)
            #expect(fallback.scannedBytes > report.scannedBytes)
            #expect(
                text(try contents(of: folder + "/BuildB/paths"))
                    == text(try contents(of: folder + "/BuildC/paths")))
        }
    }

    @Test("Index preparation reads path hashes from the seed before the destination exists")
    func sourceHashes() throws {
        try withScratchFolder { folder in
            let source = folder + "/AppA", target = folder + "/AppB"
            let build = folder + "/BuildA"
            let data = build + "/out/Intermediates.noindex/XCBuildData"
            for path in [source, target, data] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
            let node = source + "/main.c"
            let hash = Insecure.MD5.hash(data: Data(node.utf8)).map { String(format: "%02x", $0) }.joined()
            try makeBuildDatabase(
                at: data + "/build.db",
                rules: [
                    .init(key: bytes("N" + node), signature: 0, value: [0x03]),
                    .init(key: bytes("N" + build + "/main-" + hash + ".o"), signature: 0, value: [0x08]),
                ])
            let relocation = try Relocation(
                oldWorktree: source, newWorktree: target,
                oldBuildFolder: build, newBuildFolder: folder + "/BuildB")
            let url = URL(fileURLWithPath: folder + "/index.json")
            try relocation.prepareIndex(at: url)
            let index = try JSONDecoder().decode(ScanIndex.self, from: Data(contentsOf: url))
            #expect(index.patterns.contains(Data(bytes("-" + hash))))
            let readOnly = try SQLiteConnection(path: data + "/build.db", readOnly: true)
            #expect(throws: PorterError.self) {
                try readOnly.execute("CREATE TABLE must_not_write (value TEXT)")
            }
        }
    }

    @Test("Destination context never suppresses a raw occurrence in the index")
    func rawOccurrences() throws {
        try withScratchFolder { folder in
            try write("/work/AppAShared/file", to: folder + "/file")
            let pattern = BytePattern(
                old: bytes("/work/AppA"), new: bytes("/work/AppB"),
                siblings: .init(ofOld: [bytes("Shared")]))
            let index = ScanIndex.capture(root: folder, patterns: [pattern])
            #expect(index.absent["/file"] == nil)
            let decoded = try JSONDecoder().decode(ScanIndex.self, from: JSONEncoder().encode(index))
            #expect(decoded.patterns == index.patterns)
        }
    }
}
