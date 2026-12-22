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

    @Test("relocate refuses paths of different lengths and options that do not pair up")
    func relocateRefuses() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            let arguments = ["relocate", "--from-worktree", world.old, "--from-scratch-path", world.oldBuild]
            let longer = try output(
                of: tool, arguments + ["--to-worktree", world.new + "B", "--to-scratch-path", world.new + "B/.build"])
            #expect(longer.status != 0)
            #expect(!exists(world.new + "B/.build"))

            let unpaired = try output(
                of: tool,
                arguments + ["--to-worktree", world.new, "--to-scratch-path", world.newBuild, "--from-other", root])
            #expect(unpaired.status != 0)
            #expect(unpaired.errors.contains("Every --from-other needs a --to-other."))
            #expect(!exists(world.newBuild))
            #expect(try output(of: tool, ["relocate"]).status != 0)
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
