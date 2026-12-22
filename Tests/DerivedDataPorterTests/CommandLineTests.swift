import Foundation
import Testing

@testable import DerivedDataPorter

/// The tool as it is built for these tests: beside the bundle they are in, or the one their
/// resources are in, which can lie inside the first.
private let tool: String = {
    var folder = Bundle.module.bundleURL
    for _ in 0..<4 {
        folder = folder.deletingLastPathComponent()
        let candidate = folder.appendingPathComponent("ddporter").path
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue,
            FileManager.default.isExecutableFile(atPath: candidate)
        {
            return candidate
        }
    }
    return folder.appendingPathComponent("ddporter").path
}()

@Suite("The command line tool")
struct CommandLineTests {
    init() throws {
        try #require(FileManager.default.isExecutableFile(atPath: tool), "The tool is not built at \(tool)")
    }

    @Test("--version prints only the package release and exits successfully")
    func version() throws {
        let result = try output(of: tool, ["--version"])
        #expect(result.status == 0)
        #expect(result.output == PorterVersion.current + "\n")
        #expect(result.errors.isEmpty)
    }

    @Test("relocate clones and patches a build folder and says what it did")
    func relocate() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            let result = try output(
                of: tool,
                [
                    "relocate", "--from-worktree", world.old, "--to-worktree", world.new, "--from-scratch-path",
                    world.oldBuild, "--to-scratch-path", world.newBuild,
                ])
            #expect(result.status == 0, "\(result.errors)")
            #expect(result.output.contains("signatures   6 rule signatures recomputed\n"))
            #expect(result.output.contains("swift driver 1 build records rehashed\n"))
            #expect(result.output.contains("leftovers    0 files still mention an old path\n"))
            #expect(result.output.contains("  note: differs: Sources/changed.c\n"))
            #expect(try contents(of: world.newBuild + "/notes.txt") == bytes(world.notes(world.new)))
            #expect(
                try buildRules(in: world.newBuild + "/out/Intermediates.noindex/XCBuildData/build.db")
                    == world.expectedRules())
            #expect(try FileState(world.new + "/Sources/main.c").modified == [1_600_000_000, 123_456_789])
            #expect(!exists(world.newBuild + "/Logs"))

            // A second time the destination is in the way.
            let again = try output(
                of: tool,
                [
                    "relocate", "--from-worktree", world.old, "--to-worktree", world.new, "--from-scratch-path",
                    world.oldBuild, "--to-scratch-path", world.newBuild,
                ])
            #expect(again.status != 0)
            #expect(again.errors.contains("already exists"))
        }
    }

    @Test("relocate takes the folder as it is, the logs and the sources' times as they are, when told to")
    func relocateInPlace() throws {
        try withScratchFolder { root in
            var world = World(root: root)
            world.scratchName = nil
            try world.make()
            try FileManager.default.copyItem(atPath: world.oldBuild, toPath: world.newBuild)
            let other = (old: root + "/other/AppA-index", new: root + "/other/AppB-index")
            try write("the index is in \(other.old)\n", to: world.newBuild + "/index.txt")
            let result = try output(
                of: tool,
                [
                    "relocate", "--from-worktree", world.old, "--to-worktree", world.new, "--from-derived-data",
                    world.oldBuild, "--to-derived-data", world.newBuild, "--from-other", other.old, "--to-other",
                    other.new, "--in-place", "--no-source-times", "--keep-logs", "--skip-modules",
                ])
            #expect(result.status == 0, "\(result.errors)")
            #expect(result.output.contains("modules      left as they are\n"))
            #expect(result.output.contains("leftovers    0 files still mention an old path\n"))
            #expect(try contents(of: world.newBuild + "/notes.txt") == bytes(world.notes(world.new)))
            #expect(try contents(of: world.newBuild + "/index.txt") == bytes("the index is in \(other.new)\n"))
            #expect(exists(world.newBuild + "/Logs/Build/build.log"))
            #expect(try FileState(world.new + "/Sources/main.c").modified == [1_650_000_000, 123_456_789])
        }
    }

    @Test("relocate --json prints the report as one object, with progress lines on standard error")
    func relocateJSON() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            let result = try output(
                of: tool,
                [
                    "relocate", "--from-worktree", world.old, "--to-worktree", world.new, "--from-scratch-path",
                    world.oldBuild, "--to-scratch-path", world.newBuild, "--json", "--progress-json",
                ])
            #expect(result.status == 0, "\(result.errors)")
            #expect(result.output.split(separator: "\n").count == 1)
            let report = try #require(
                try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            #expect(report["version"] is String)
            #expect(report["isComplete"] as? Bool == true)
            #expect(report["leftovers"] as? [String] == [])
            #expect((report["patchedFiles"] as? Int ?? 0) > 0)
            #expect((report["scannedBytes"] as? Int ?? 0) > 0)
            #expect(report["indexedFiles"] as? Int == 0)
            #expect(report["totalDuration"] is Double)
            let steps = try #require(report["steps"] as? [[String: Any]])
            #expect(!steps.isEmpty)
            #expect(steps.allSatisfy { $0["step"] is String && $0["duration"] is Double })
            #expect(report["cloneDuration"] is Double)
            #expect((report["summary"] as? String)?.contains("leftovers    0 files still mention") == true)

            let lines = result.errors.split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
            #expect(!lines.isEmpty)
            #expect(lines.count == result.errors.split(separator: "\n").count, "\(result.errors)")
            #expect(lines.first?["step"] as? String == "clone")
            #expect(lines.contains { $0["total"] is Int && $0["done"] is Int })
        }
    }

    @Test("relocate --prepare-index-only --json prints one object")
    func prepareIndexJSON() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            let index = root + "/seed.index"
            let result = try output(
                of: tool,
                [
                    "relocate", "--from-worktree", world.old, "--to-worktree", world.new, "--from-scratch-path",
                    world.oldBuild, "--to-scratch-path", world.newBuild, "--scan-index", index,
                    "--prepare-index-only", "--json",
                ])
            #expect(result.status == 0, "\(result.errors)")
            let report = try #require(
                try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            #expect(report["isComplete"] as? Bool == true)
            // The same keys as the report of a relocation, so that one schema reads both.
            #expect(report["leftovers"] as? [String] == [])
            #expect((report["steps"] as? [Any])?.isEmpty == true)
            #expect(report["patchedFiles"] as? Int == 0)
            #expect(report["summary"] is String)
            #expect(exists(index))
            #expect(!exists(world.newBuild))
        }
    }

    @Test("relocate ends with 2 when a file still mentions an old path")
    func relocateIncomplete() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            try FileManager.default.copyItem(atPath: world.oldBuild, toPath: world.newBuild)
            let locked = world.newBuild + "/out/escaped.json"
            #expect(chflags(locked, UInt32(UF_IMMUTABLE)) == 0)
            defer { chflags(locked, 0) }
            let result = try output(
                of: tool,
                [
                    "relocate", "--from-worktree", world.old, "--to-worktree", world.new, "--from-scratch-path",
                    world.oldBuild, "--to-scratch-path", world.newBuild, "--in-place", "--json",
                ])
            #expect(result.status == 2, "\(result.errors)")
            let report = try #require(
                try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            #expect(report["isComplete"] as? Bool == false)
            #expect(report["leftovers"] as? [String] == [locked])
        }
    }

    @Test("relocate takes a worker cap, and changes to it and its QoS on standard input")
    func relocateControlled() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = [
                "relocate", "--from-worktree", world.old, "--to-worktree", world.new, "--from-scratch-path",
                world.oldBuild, "--to-scratch-path", world.newBuild, "--json", "--max-workers", "1",
                "--control-stdin",
            ]
            let input = Pipe()
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            input.fileHandleForWriting.write(Data("max-workers 2\nraise user-initiated\nunknown line\n".utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            #expect(exists(world.newBuild))
        }
    }

    @Test("relocate stops after SIGTERM and ends with 143")
    func relocateTerminated() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            // A full pipe holds the tool at its first progress line, inside the relocation and
            // after it began to listen for SIGTERM.
            var ends: [Int32] = [0, 0]
            try #require(pipe(&ends) == 0)
            defer { close(ends[0]) }
            _ = fcntl(ends[1], F_SETFL, O_NONBLOCK)
            let filler = [UInt8](repeating: 0x20, count: 4096)
            while write(ends[1], filler, filler.count) > 0 {}
            _ = fcntl(ends[1], F_SETFL, 0)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = [
                "relocate", "--from-worktree", world.old, "--to-worktree", world.new, "--from-scratch-path",
                world.oldBuild, "--to-scratch-path", world.newBuild, "--json", "--progress-json",
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
            try process.run()
            try? (process.standardError as? FileHandle)?.close()

            // The signal is handled once it is delivered, not when the progress line is written.
            Thread.sleep(forTimeInterval: 0.5)
            #expect(process.isRunning)
            kill(process.processIdentifier, SIGTERM)
            Thread.sleep(forTimeInterval: 0.2)
            var buffer = [UInt8](repeating: 0, count: 4096)
            while read(ends[0], &buffer, buffer.count) > 0 {}
            process.waitUntilExit()
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus == 143)
        }
    }

    @Test("relocate refuses paths of different lengths and options that do not pair up")
    func relocateRefuses() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            let arguments = ["relocate", "--from-worktree", world.old, "--from-scratch-path", world.oldBuild]
            let longer = try output(
                of: tool, arguments + ["--to-worktree", world.new + "B", "--to-scratch-path", world.new + "B/.build"])
            #expect(longer.status == 1)
            #expect(!exists(world.new + "B/.build"))

            let unpaired = try output(
                of: tool,
                arguments + ["--to-worktree", world.new, "--to-scratch-path", world.newBuild, "--from-other", root])
            // Wrong options end with 64 (EX_USAGE), as the exit codes of relocate say.
            #expect(unpaired.status == 64)
            #expect(unpaired.errors.contains("Every --from-other needs a --to-other."))
            #expect(!exists(world.newBuild))
            #expect(try output(of: tool, ["relocate"]).status == 64)
            let misspelled = try output(
                of: tool,
                arguments + ["--to-worktree", world.new, "--to-scratch-path", world.newBuild, "--jsn"])
            #expect(misspelled.status == 64)
            #expect(!exists(world.newBuild))
        }
    }

    @Test("check lists the files that mention a path, and ends with 2 if there are any")
    func check() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            #expect(try world.relocation().run().isComplete)

            // A profile keeps the paths it was written with. A relocation does not count it; this does.
            let profile = world.newBuild + "/out/default.profraw"
            let relocated = try output(of: tool, ["check", "--path", world.old, world.newBuild])
            #expect(relocated.status == 2)
            #expect(relocated.output == "1 files still mention an old path\n  \(profile)\n")
            try FileManager.default.removeItem(atPath: profile)
            let clean = try output(of: tool, ["check", "--path", world.old, world.newBuild])
            #expect(clean.status == 0)
            #expect(clean.output == "0 files still mention an old path\n")

            let old = try output(of: tool, ["check", "--path", world.old, world.oldBuild])
            #expect(old.status == 2)
            #expect(old.output.contains("  " + world.oldBuild + "/notes.txt\n"))
            // What stands beside the checkout is another path, and both can be asked for.
            let shared = try output(of: tool, ["check", "--path", world.shared, world.newBuild])
            #expect(shared.status == 2)
            #expect(shared.output.contains("  " + world.newBuild + "/notes.txt\n"))
            let both = try output(of: tool, ["check", "--path", world.old, "--path", world.new, world.newBuild])
            #expect(both.status == 2)
        }
    }

    #if arch(arm64)
    @Test(
        "check reads a signed program that was changed in its file while the system runs it",
        .enabled(if: Toolchain.isAvailable))
    func checkReadsAChangedProgram() throws {
        try withScratchFolder { root in
            try makeFolder(root + "/build")
            try write(WaitingProgram.source, to: root + "/main.c")
            try Toolchain.clang([root + "/main.c", "-o", root + "/build/main"])
            let running = try WaitingProgram(root + "/build/main")
            defer { running.finish() }
            #expect(running.said == root + "/main.c\n")

            // As a patch leaves a file that it writes to: other bytes at the same place of the same file.
            let image = try contents(of: root + "/build/main")
            let name = try #require(image.firstRange(of: bytes(root + "/main.c\0")))
            let file = try #require(FileHandle(forUpdatingAtPath: root + "/build/main"))
            try file.seek(toOffset: UInt64(name.lowerBound + root.utf8.count))
            try file.write(contentsOf: Data("/mein.c".utf8))
            try file.close()

            // A search maps the file into memory. The system ends a process that reads a page of a
            // signed file which no longer hashes to what its signature says, unless the mapping
            // asks to be spared; then the bytes are read as they now are.
            let changed = try output(of: tool, ["check", "--path", root + "/mein.c", root + "/build"])
            #expect(changed.status == 2, "ended with \(changed.status) \(changed.errors)")
            #expect(changed.output == "1 files still mention an old path\n  \(root)/build/main\n")
            let before = try output(of: tool, ["check", "--path", root + "/main.c", root + "/build"])
            #expect(before.status == 0, "ended with \(before.status) \(before.errors)")
        }
    }
    #endif

    @Test("unit-name and xcode-suffix print what the compilers and Xcode derive from a path")
    func names() throws {
        let unit = try #require(try Fixture.rows("unit-names.tsv").first)
        #expect(try output(of: tool, ["unit-name", unit[1]]).output == unit[2] + "\n")
        let folder = try #require(try Fixture.rows("xcode-folders.tsv").first)
        let suffix = try #require(folder[1].split(separator: "-").last)
        #expect(try output(of: tool, ["xcode-suffix", folder[0]]).output == suffix + "\n")
        let help = try output(of: tool, ["--help"])
        #expect(help.status == 0)
        for command in ["relocate", "check", "unit-name", "xcode-suffix"] { #expect(help.output.contains(command)) }
    }
}
