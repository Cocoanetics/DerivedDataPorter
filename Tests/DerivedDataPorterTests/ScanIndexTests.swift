import CryptoKit
import Foundation
import Testing

@testable import DerivedDataPorter

@Suite("Seed scan index")
struct ScanIndexTests {
    @Test("Indexed negatives skip clones, hits are patched at their places and changed files are scanned")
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
            func entry(_ name: String) -> ScanIndex.Entry? {
                index.validated(against: source).entry(for: clone + name, clonedAs: clone + name, root: clone)?.0
            }
            // Only an index checked against the seed knows which of its files are still as indexed.
            #expect(index.entry(for: clone + "/present", clonedAs: clone + "/present", root: clone) == nil)
            #expect(entry("/absent")?.candidates == [])
            #expect(entry("/present")?.candidates.first == 0)
            #expect(index.supports([pattern]))
            #expect(!index.supports([BytePattern(old: bytes("other"), new: bytes("newer"))]))
            let tally = Tally()
            let patched = Relocator.patchTree(
                at: clone, mapping: mapping, tally: tally, index: index, sourceRoot: source,
                check: .init(patterns: [pattern], packed: [], packedHitsHold: false))
            #expect(tally["indexedFiles"] == 1)
            #expect(tally["recordedFiles"] == 1)
            #expect(tally["scannedBytes"] == 0)
            #expect(patched.recorded[clone + "/present"]?.isScanned == false)
            #expect(patched.recorded[clone + "/present"]?.isChecked == true)
            #expect(patched.untouched[clone + "/absent"] != nil)
            #expect(text(try contents(of: clone + "/present")) == "/work/AppB/file")
            try write("/work/AppA/new", to: source + "/absent")
            #expect(entry("/absent") == nil)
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
            let indexURL = URL(fileURLWithPath: folder + "/index")
            try indexed.prepareIndex(at: indexURL)
            let report = try indexed.run(indexAt: indexURL)
            #expect(report.isComplete)
            #expect(report.indexedFiles == 1)
            #expect(report.recordedFiles == 1)
            #expect(text(try contents(of: folder + "/BuildB/paths")) == target + "/main.swift")
            let uncached = try Relocation(
                oldWorktree: source, newWorktree: target,
                oldBuildFolder: build, newBuildFolder: folder + "/BuildC",
                alignsSourceTimes: false, refreshesModules: false)
            let fallback = try uncached.run(indexAt: URL(fileURLWithPath: folder + "/missing"))
            #expect(fallback.isComplete)
            #expect(fallback.indexedFiles == 0)
            #expect(fallback.recordedFiles == 0)
            #expect(fallback.scannedBytes > report.scannedBytes)
            #expect(
                text(try contents(of: folder + "/BuildB/paths"))
                    == text(try contents(of: folder + "/BuildC/paths")))
        }
    }

    @Test("Files created or changed in the seed after indexing are scanned and checked in full")
    func changedSinceIndex() throws {
        try withScratchFolder { folder in
            let source = folder + "/AppA", target = folder + "/AppB"
            let build = folder + "/BuildA"
            for path in [source, target, build] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
            try write("nothing to relocate", to: build + "/changed")
            try write(source + "/kept.swift", to: build + "/kept")
            let relocation = try Relocation(
                oldWorktree: source, newWorktree: target,
                oldBuildFolder: build, newBuildFolder: folder + "/BuildB",
                alignsSourceTimes: false, refreshesModules: false)
            let indexURL = URL(fileURLWithPath: folder + "/index")
            try relocation.prepareIndex(at: indexURL)
            try write("now " + source + "/a.swift", to: build + "/changed")
            try write(source + "/b.swift", to: build + "/created")
            let report = try relocation.run(indexAt: indexURL)
            #expect(report.isComplete)
            #expect(report.indexedFiles == 0)
            #expect(report.recordedFiles == 1)
            #expect(report.patchedFiles == 3)
            #expect(text(try contents(of: folder + "/BuildB/changed")) == "now " + target + "/a.swift")
            #expect(text(try contents(of: folder + "/BuildB/created")) == target + "/b.swift")
            #expect(text(try contents(of: folder + "/BuildB/kept")) == target + "/kept.swift")
        }
    }

    @Test("Only --verify-all reads the files patched at recorded places once more")
    func verifiesAll() throws {
        try withScratchFolder { folder in
            let source = folder + "/AppA", target = folder + "/AppB"
            let build = folder + "/BuildA"
            for path in [source, target, build] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
            try write(String(repeating: "x", count: 100_000) + source + "/main.swift", to: build + "/paths")
            let indexURL = URL(fileURLWithPath: folder + "/index")
            var reports: [Relocation.Report] = []
            for (name, verifiesAll) in [("BuildB", false), ("BuildC", true)] {
                let relocation = try Relocation(
                    oldWorktree: source, newWorktree: target,
                    oldBuildFolder: build, newBuildFolder: folder + "/" + name,
                    alignsSourceTimes: false, refreshesModules: false, verifiesAll: verifiesAll)
                if reports.isEmpty { try relocation.prepareIndex(at: indexURL) }
                reports.append(try relocation.run(indexAt: indexURL))
            }
            #expect(reports.allSatisfy { $0.isComplete && $0.recordedFiles == 1 })
            #expect(reports[0].scannedBytes == 0)
            #expect(reports[1].scannedBytes > 100_000)
        }
    }

    @Test("Without an index, a patched file is checked right after the scan that patched it, and once")
    func scannedChecks() throws {
        try withScratchFolder { folder in
            let source = folder + "/AppA", target = folder + "/AppB"
            let build = folder + "/BuildA"
            for path in [source, target, build] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
            let paths = String(repeating: "x", count: 100_000) + source + "/main.swift"
            try write(paths, to: build + "/paths")
            var reports: [Relocation.Report] = []
            for (name, verifiesAll) in [("BuildB", false), ("BuildC", true)] {
                let relocation = try Relocation(
                    oldWorktree: source, newWorktree: target,
                    oldBuildFolder: build, newBuildFolder: folder + "/" + name,
                    alignsSourceTimes: false, refreshesModules: false, verifiesAll: verifiesAll)
                reports.append(try relocation.run())
            }
            #expect(reports.allSatisfy { $0.isComplete && $0.patchedFiles == 1 && $0.recordedFiles == 0 })
            #expect(reports[0].scannedBytes == paths.utf8.count)
            #expect(reports[1].scannedBytes == 2 * paths.utf8.count)
            #expect(reports[0].tally["checkedScannedFiles"] == 1)

            // Only a check whose paths begin with a scanned pattern can rely on the places it passed.
            let mapping = try PathMapping(pairs: [.init(old: source, new: target)])
            let clone = folder + "/BuildD"
            try Relocator.clone(from: build, to: clone)
            let other = BytePattern(old: bytes("x" + source), new: bytes("x" + target))
            let patched = Relocator.patchTree(
                at: clone, mapping: mapping, tally: Tally(),
                check: .init(patterns: [other], packed: [], packedHitsHold: false))
            #expect(patched.recorded.isEmpty)
        }
    }

    @Test("A packed path is searched for in full where the places came from a scan, not an index")
    func scannedPackedLeftovers() throws {
        try withScratchFolder { folder in
            let pair = PathMapping.Pair(old: "/work/AppA", new: "/work/AppB")
            let packed = PackedStrings.patterns(finding: [pair])
            let old = try #require(PackedStrings.patterns(for: [pair]).first { $0.shift == 0 })
            let file = folder + "/Module.pcm"
            try write([0x11, 0x22] + old.old + [0x33], to: file)
            let stamp = try #require(FileStamp(path: file))
            let check = Relocator.RecordedCheck(patterns: [], packed: packed, packedHitsHold: true)
            let entry = ScanIndex.Entry(stamp: stamp)
            let indexed = Relocator.RecordedPatch(stamp: stamp, entry: entry)
            #expect(!check.finds(in: file, patch: indexed, reach: 0))
            let scanned = Relocator.RecordedPatch(stamp: stamp, entry: entry, isScanned: true)
            #expect(check.finds(in: file, patch: scanned, reach: 0))
        }
    }

    @Test("The check around recorded places finds an old path left there and nothing it was not told of")
    func targetedLeftovers() throws {
        try withScratchFolder { folder in
            let file = folder + "/file"
            try write("xxxxx/work/AppA/file", to: file)
            let pattern = BytePattern(old: bytes("/work/AppA"), new: bytes("/work/AppA"))
            let stamp = try #require(FileStamp(path: file))
            func leftovers(near candidates: [Int]) -> [String] {
                let entry = ScanIndex.Entry(stamp: stamp, candidates: candidates)
                return Relocator.leftovers(
                    at: folder, patterns: [pattern],
                    recorded: [file: .init(stamp: stamp, entry: entry)], reach: 10)
            }
            #expect(leftovers(near: [5]) == [file])
            #expect(leftovers(near: [17]) == [])
            // Once the file changed, it is read in full.
            try write("xxxxx/work/AppA/file2", to: file)
            #expect(leftovers(near: []) == [file])
        }
    }

    @Test("Packed paths in a precompiled module are replaced at the recorded places")
    func packedHits() throws {
        try withScratchFolder { folder in
            let source = folder + "/AppA", target = folder + "/AppB"
            let build = folder + "/BuildA"
            for path in [source, target, build] {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            }
            let pair = PathMapping.Pair(old: source, new: target)
            let old = try #require(PackedStrings.patterns(for: [pair]).first { $0.shift == 0 })
            try write([0x11, 0x22] + old.old + [0x33], to: build + "/Module.pcm")
            let relocation = try Relocation(
                oldWorktree: source, newWorktree: target,
                oldBuildFolder: build, newBuildFolder: folder + "/BuildB",
                alignsSourceTimes: false, refreshesModules: false)
            let indexURL = URL(fileURLWithPath: folder + "/index")
            try relocation.prepareIndex(at: indexURL)
            let index = try ScanIndex(data: Data(contentsOf: indexURL))
            #expect(index.files["/Module.pcm"]?.packedHits.first == 2)
            let report = try relocation.run(indexAt: indexURL)
            #expect(report.isComplete)
            #expect(report.recordedFiles == 1)
            #expect(report.scannedBytes == 0)
            let patched = try contents(of: folder + "/BuildB/Module.pcm")
            #expect(Array(patched[2..<(2 + old.new.count)]) == old.new)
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
            let url = URL(fileURLWithPath: folder + "/index")
            try relocation.prepareIndex(at: url)
            let index = try ScanIndex(data: Data(contentsOf: url))
            #expect(index.patterns.contains(Data(bytes("-" + hash))))
            #expect(index.files["/out/Intermediates.noindex/XCBuildData/build.db"]?.kind == .database)
            let readOnly = try SQLiteConnection(path: data + "/build.db", readOnly: true)
            #expect(throws: PorterError.self) {
                try readOnly.execute("CREATE TABLE must_not_write (value TEXT)")
            }
        }
    }

    @Test("Destination context never suppresses a raw occurrence in the index, which reads back as written")
    func rawOccurrences() throws {
        try withScratchFolder { folder in
            try write("/work/AppAShared/file and /work/AppA", to: folder + "/file")
            try write("", to: folder + "/empty")
            let pattern = BytePattern(
                old: bytes("/work/AppA"), new: bytes("/work/AppB"),
                siblings: .init(ofOld: [bytes("Shared")]))
            let index = ScanIndex.capture(root: folder, patterns: [pattern])
            #expect(index.files["/file"]?.candidates == [0, 26])
            #expect(index.files["/empty"]?.candidates == [])
            let decoded = try ScanIndex(data: index.encoded())
            #expect(decoded.patterns == index.patterns)
            #expect(decoded.files == index.files)
            #expect(throws: PorterError.self) { try ScanIndex(data: Data("{}".utf8)) }
            #expect(throws: PorterError.self) { try ScanIndex(data: index.encoded().prefix(20)) }
        }
    }

    @Test("A damaged index is rejected instead of trusted")
    func damaged() throws {
        // A header, then a count of patterns far beyond the bytes that follow.
        let huge = Data(bytes("DDPI") + [2, 0, 0, 0] + [UInt8](repeating: 0xff, count: 8) + [0x7f])
        #expect(throws: PorterError.self) { try ScanIndex(data: huge) }
        let stamp = FileStamp(inode: 1, size: 4, modified: 0, changed: 0)
        let outside = ScanIndex(
            patterns: [], packed: [], files: ["/file": .init(stamp: stamp, candidates: [1, 10])])
        #expect(throws: PorterError.self) { try ScanIndex(data: outside.encoded()) }
        let inside = ScanIndex(patterns: [], packed: [], files: ["/file": .init(stamp: stamp, candidates: [1, 3])])
        #expect(try ScanIndex(data: inside.encoded()).files == inside.files)
    }
}
