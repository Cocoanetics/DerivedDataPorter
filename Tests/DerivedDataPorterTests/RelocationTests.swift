import Foundation
import Testing

@testable import DerivedDataPorter

/// Two checkouts with names of one length, a folder beside the first whose name begins with the
/// first one's, and a build folder of the first, made by hand: a file for each way a path is
/// kept, and the records of a small build.
struct World {
    let root: String
    var oldName = "AppA"
    var newName = "AppB"
    /// Where the build folder is, below a checkout: the scratch folder of `swift build`, or
    /// nil for a folder of Xcode's beside the checkouts.
    var scratchName: String? = ".build"

    var old: String { root + "/work/" + oldName }
    var new: String { root + "/work/" + newName }
    var shared: String { old + "Shared" }
    var oldBuild: String { buildFolder(old) }
    var newBuild: String { buildFolder(new) }
    /// Xcode has its records under `Build`, `swift build` under `out`.
    var products: String { scratchName == nil ? "Build" : "out" }
    var isDistinctive: Bool { PathMapping.isDistinctive(oldName) }

    func buildFolder(_ checkout: String) -> String {
        if let scratchName { return checkout + "/" + scratchName }
        let name = (checkout as NSString).lastPathComponent
        return root + "/DerivedData/" + name + "-" + String(repeating: checkout == old ? "a" : "b", count: 28)
    }

    func name(_ checkout: String) -> String { (checkout as NSString).lastPathComponent }

    func plan(_ checkout: String) -> TaskPlan {
        var plan = TaskPlan(checkout: checkout)
        plan.shared = shared
        plan.objects = buildFolder(checkout) + "/" + products + "/Objects"
        return plan
    }

    /// An object file as Swift Build names it where two sources of a target have the same name:
    /// after a hash of its source's path.
    func hashedObject(_ checkout: String) -> String {
        let hash = text(md5Hex(bytes(checkout + "/Sources/main.c")))
        return buildFolder(checkout) + "/" + products + "/Objects/main-" + hash + ".o"
    }

    /// The rules llbuild keeps for the build of a checkout, with the one for that object file.
    func rules(_ checkout: String, manifest: BuildManifest) throws -> [Fixture.Rule] {
        let object = hashedObject(checkout)
        let rule = Fixture.Rule(key: bytes("N" + object), signature: manifest.nodeSignature(object), value: [0x08])
        return (try plan(checkout).rules(manifest) + [rule]).sorted { $0.key.lexicographicallyPrecedes($1.key) }
    }

    func driverHash(_ checkout: String) throws -> String {
        try #require(SwiftDriverRecord.argumentsHash(Array(plan(checkout).driverArguments.dropFirst(3))))
    }

    // What the files of the build folder hold, for a checkout.

    func notes(_ checkout: String) -> String {
        "built from \(checkout)\nwith \(shared)/include\ninto \(buildFolder(checkout))\nas \(checkout)\n"
    }

    func escaped(_ checkout: String) -> String {
        "{\"source\": \"\(checkout)/Sources/main.c\", \"shared\": \"\(shared)/include\"}"
            .replacingOccurrences(of: "/", with: "\\/")
    }

    func binary(_ checkout: String) -> [UInt8] {
        [0x00, 0x01] + bytes(checkout + "/Sources/main.c") + [0x00] + bytes(shared + "/include/shared.h") + [
            0xff, 0xfe,
        ]
            + bytes(buildFolder(checkout) + "/main.o") + [0x00]
    }

    /// The folder's name where it stands alone: in the forms a package's identity takes, and bare.
    func names(_ checkout: String, bare: String) -> String {
        let name = name(checkout)
        return "PACKAGE-TARGET:\(name) PACKAGE-PRODUCT:\(name)_Tool PACKAGE-TARGET:\(oldName)Shared "
            + "<string>\(name).Tool</string> | \(bare) \(bare.lowercased()) \(oldName)Shared\n"
    }

    func generated(_ checkout: String) -> String {
        buildFolder(checkout) + "/plugins/outputs/" + name(checkout).lowercased() + "/Tool/generated.txt\n"
    }

    func unit(_ checkout: String) -> [UInt8] {
        [0x49, 0x44, 0x58, 0x55, 0x00] + bytes(checkout + buildFolder(checkout) + "/main.o") + [0x00, 0xff]
    }

    func unitName(_ checkout: String) -> String {
        IndexStoreRelocator.unitName(forOutputPath: buildFolder(checkout) + "/main.o")
    }

    let profile: [UInt8] = [0xff, 0x6c, 0x70, 0x72, 0x6f, 0x66, 0x69, 0x81]

    /// Makes the checkouts, the folder beside them and the build folder of the old checkout.
    func make() throws {
        for checkout in [old, new] {
            try makeFolder(checkout + "/Sources")
            try write("int main(void) { return 0; }\n", to: checkout + "/Sources/main.c")
        }
        // As long as the one it was built from: only what is in it tells that it was edited.
        try write("// as it was built\n", to: old + "/Sources/changed.c")
        try write("// edited after it\n", to: new + "/Sources/changed.c")
        try write("// new\n", to: new + "/Sources/added.c")
        try makeFolder(shared + "/include")
        try write("#define SHARED 1\n", to: shared + "/include/shared.h")
        try setModificationTime(of: old + "/Sources/main.c", seconds: 1_600_000_000)
        try setModificationTime(of: new + "/Sources/main.c", seconds: 1_650_000_000)
        try setModificationTime(of: new + "/Sources/changed.c", seconds: 1_650_000_001)
        try setModificationTime(of: new + "/Sources/added.c", seconds: 1_650_000_002)
        try setModificationTime(of: old + "/Sources", seconds: 1_600_000_100)
        try setModificationTime(of: new + "/Sources", seconds: 1_650_000_100)

        let build = oldBuild
        let out = build + "/" + products
        try makeFolder(out + "/Objects")
        try write(notes(old), to: build + "/notes.txt")
        try write(escaped(old), to: out + "/escaped.json")
        try write(binary(old), to: out + "/data.bin")
        try write(names(old, bare: oldName), to: out + "/names.txt")
        try write(profile + bytes(old + "/Sources/main.c"), to: out + "/default.profraw")
        try FileManager.default.createSymbolicLink(
            atPath: out + "/source-link", withDestinationPath: old + "/Sources/main.c")
        try FileManager.default.createSymbolicLink(
            atPath: out + "/shared-link", withDestinationPath: shared + "/include/shared.h")
        try FileManager.default.createSymbolicLink(atPath: out + "/relative-link", withDestinationPath: "../notes.txt")
        try makeDatabase(
            at: out + "/records.sqlite",
            """
            CREATE TABLE files (path TEXT PRIMARY KEY, note BLOB);
            INSERT INTO files VALUES ('\(old)/Sources/main.c', CAST('\(notes(old))' AS BLOB));
            INSERT INTO files VALUES ('\(shared)/include/shared.h', x'00');
            """)

        try makeFolder(build + "/Logs/Build")
        try write("a log that names \(old)\n", to: build + "/Logs/Build/build.log")
        try makeFolder(build + "/plugins/outputs/" + oldName.lowercased() + "/Tool")
        try write(generated(old), to: build + "/plugins/outputs/" + oldName.lowercased() + "/Tool/generated.txt")
        try makeFolder(out + "/Tool.bundle")
        try write("resource\n", to: out + "/Tool.bundle/resource.txt")
        try setModificationTime(of: out + "/Tool.bundle", seconds: 1_500_000_000)

        // What an editor's index and the compilers' caches leave.
        try makeFolder(build + "/index/store/v5/units")
        try write(unit(old), to: build + "/index/store/v5/units/" + unitName(old))
        try makeFolder(build + "/index/db/v13/p100")
        try write("a database keyed by hashes of paths\n", to: build + "/index/db/v13/p100/data.mdb")
        try makeFolder(out + "/ModuleCache.noindex/3ABC")
        try write("a module built on demand\n", to: out + "/ModuleCache.noindex/3ABC/Foo-1.pcm")

        // The records of the build.
        let plan = plan(old)
        let buildData = out + "/Intermediates.noindex/XCBuildData"
        let description = buildData + "/0123456789abcdef0123456789abcdef.xcbuilddata"
        try makeFolder(description)
        try write(plan.manifest, to: description + "/manifest.json")
        try write(plan.taskStore, to: description + "/task-store.msgpack")
        try makeBuildDatabase(
            at: buildData + "/build.db",
            rules: try rules(old, manifest: try BuildManifest(contentsOf: description + "/manifest.json")))
        try write("object of \(old)/Sources/main.c\n", to: hashedObject(old))
        try write(bytes("priors\u{0}") + bytes(try driverHash(old)) + [0x00], to: out + "/Objects/Tool-master.priors")
    }

    /// The rules llbuild would keep for the same build of the new checkout.
    func expectedRules() throws -> [Fixture.Rule] {
        try withScratchFolder { folder in
            try write(plan(new).manifest, to: folder + "/manifest.json")
            return try rules(new, manifest: try BuildManifest(contentsOf: folder + "/manifest.json"))
        }
    }

    func relocation(clones: Bool = true, alignsSourceTimes: Bool = true, keepsLogs: Bool = false) throws -> Relocation {
        try Relocation(
            oldWorktree: old, newWorktree: new, oldBuildFolder: oldBuild, newBuildFolder: newBuild, clones: clones,
            alignsSourceTimes: alignsSourceTimes, keepsLogs: keepsLogs)
    }
}

/// Every file below a folder with what it holds and when it was written; a link with where it leads.
private func snapshot(of root: String) throws -> [String: [String]] {
    let listing = TreeListing(root: root)
    var result: [String: [String]] = [:]
    for file in listing.files {
        let state = try FileState(file)
        result[file] = [text(md5Hex(try contents(of: file))), "\(state.modified)", "\(state.inode)"]
    }
    for link in listing.symlinks {
        result[link] = [try FileManager.default.destinationOfSymbolicLink(atPath: link)]
    }
    for directory in listing.directories { result[directory] = ["\(try FileState(directory).modified)"] }
    return result
}

@Suite("A whole relocation")
struct RelocationTests {
    @Test(
        "The clone of a build folder is the build folder of the new checkout",
        arguments: [["AppA", "AppB"], ["Tool-agent-01", "Tool-agent-02"]])
    func relocates(names: [String]) throws {
        try withScratchFolder { root in
            let world = World(root: root, oldName: names[0], newName: names[1])
            try world.make()
            let before = try snapshot(of: world.oldBuild)
            let report = try world.relocation().run()

            let build = world.newBuild
            let out = build + "/out"
            #expect(report.isComplete)
            #expect(report.leftovers == [])
            #expect(report.notes == ["differs: Sources/changed.c"])
            #expect(report.tasksThatRunAgain == [:])
            #expect(report.modulesLeftAlone == [:])
            // Six rules of llbuild's and the Swift driver's record.
            #expect(report.recomputedSignatures == 7)
            #expect(report.untouchedProfiles == 1)
            #expect(report.summary.contains("0 files still mention an old path"))
            #expect(report.summary.contains("6 rule signatures recomputed"))
            #expect(report.summary.contains("1 build records rehashed"))

            // Paths as text, as JSON, between other bytes, in links and in a database.
            #expect(try contents(of: build + "/notes.txt") == bytes(world.notes(world.new)))
            #expect(try contents(of: out + "/escaped.json") == bytes(world.escaped(world.new)))
            #expect(try contents(of: out + "/data.bin") == world.binary(world.new))
            #expect(
                try FileManager.default.destinationOfSymbolicLink(atPath: out + "/source-link")
                    == world.new + "/Sources/main.c")
            #expect(
                try FileManager.default.destinationOfSymbolicLink(atPath: out + "/shared-link")
                    == world.shared + "/include/shared.h")
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: out + "/relative-link") == "../notes.txt")
            let database = try SQLiteConnection(path: out + "/records.sqlite")
            let rows = try database.rows("SELECT path, note FROM files ORDER BY rowid")
            #expect(
                rows.map { text($0[0].bytes) } == [world.new + "/Sources/main.c", world.shared + "/include/shared.h"])
            #expect(rows[0][1].bytes == bytes(world.notes(world.new)))
            #expect(try database.rows("PRAGMA integrity_check").map { text($0[0].bytes) } == ["ok"])

            // The name alone changes where it is the package's, and anywhere once no other thing has such a name.
            let bare = world.isDistinctive ? world.newName : world.oldName
            #expect(try contents(of: out + "/names.txt") == bytes(world.names(world.new, bare: bare)))
            let outputs = build + "/plugins/outputs/" + world.newName.lowercased()
            #expect(try contents(of: outputs + "/Tool/generated.txt") == bytes(world.generated(world.new)))
            #expect(!exists(build + "/plugins/outputs/" + world.oldName.lowercased()))

            // A profile keeps the names it was written with.
            #expect(try contents(of: out + "/default.profraw") == world.profile + bytes(world.old + "/Sources/main.c"))

            // A file named after a hash of its source's path is named after the new path, and
            // the records of the build, compared below, know it under that name.
            #expect(
                try contents(of: world.hashedObject(world.new)) == bytes("object of \(world.new)/Sources/main.c\n"))
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: out + "/Objects").sorted() == [
                    "Tool-master.priors", (world.hashedObject(world.new) as NSString).lastPathComponent,
                ])
            #expect(report.summary.contains("1 files renamed"))

            // What cannot be patched is gone, and the unit has the name of its new path.
            #expect(!exists(build + "/Logs"))
            #expect(!exists(build + "/index/db/v13"))
            #expect(!exists(out + "/ModuleCache.noindex/3ABC"))
            let units = build + "/index/store/v5/units"
            #expect(try FileManager.default.contentsOfDirectory(atPath: units) == [world.unitName(world.new)])
            #expect(try contents(of: units + "/" + world.unitName(world.new)) == world.unit(world.new))

            // The records of the build are those of a build of the new checkout.
            let buildData = out + "/Intermediates.noindex/XCBuildData"
            #expect(try buildRules(in: buildData + "/build.db") == world.expectedRules())
            #expect(
                try contents(of: out + "/Objects/Tool-master.priors")
                    == bytes("priors\u{0}") + bytes(try world.driverHash(world.new)) + [0x00])
            // The task store has the new paths, and nothing else in it has changed.
            var stored = world.plan(world.new)
            stored.copyActionHash = world.plan(world.old).copyHash
            #expect(
                try contents(of: buildData + "/0123456789abcdef0123456789abcdef.xcbuilddata/task-store.msgpack")
                    == stored.taskStore)

            // Times: a folder of the build as it was, and a source that is the same as it was built.
            #expect(try FileState(out + "/Tool.bundle").modified == [1_500_000_000, 123_456_789])
            #expect(try FileState(world.new + "/Sources/main.c").modified == [1_600_000_000, 123_456_789])
            #expect(try FileState(world.new + "/Sources/changed.c").modified == [1_650_000_001, 123_456_789])
            #expect(try FileState(world.new + "/Sources/added.c").modified == [1_650_000_002, 123_456_789])
            #expect(try FileState(world.new + "/Sources").modified == [1_600_000_100, 123_456_789])

            // The build folder it was cloned from is as it was.
            #expect(try snapshot(of: world.oldBuild) == before)
        }
    }

    @Test("A build folder of Xcode's beside the checkouts is relocated with the folders it names besides")
    func relocatesDerivedData() throws {
        try withScratchFolder { root in
            var world = World(root: root)
            world.scratchName = nil
            try world.make()
            // Xcode keeps a second folder for a package, named after the first.
            let oldIndex = world.oldBuild + ".noindex"
            let newIndex = world.newBuild + ".noindex"
            try write(
                "index in \(oldIndex)/Index.noindex and \(world.oldBuild)/Index.noindex\n",
                to: world.oldBuild + "/info.txt")
            try makeFolder(oldIndex)
            try write("stays as it is: \(world.old)\n", to: oldIndex + "/outside.txt")

            let report = try Relocation(
                oldWorktree: world.old, newWorktree: world.new, oldBuildFolder: world.oldBuild,
                newBuildFolder: world.newBuild, otherFolders: [(old: oldIndex, new: newIndex)]
            ).run()
            #expect(report.isComplete)
            #expect(report.recomputedSignatures == 7)
            let build = world.newBuild
            #expect(try contents(of: build + "/notes.txt") == bytes(world.notes(world.new)))
            #expect(
                try contents(of: build + "/info.txt")
                    == bytes("index in \(newIndex)/Index.noindex and \(build)/Index.noindex\n"))
            #expect(
                try buildRules(in: build + "/Build/Intermediates.noindex/XCBuildData/build.db") == world.expectedRules()
            )
            #expect(!exists(build + "/Logs"))
            // The path of the other folder is replaced; the folder is neither copied nor touched.
            #expect(!exists(newIndex))
            #expect(try contents(of: oldIndex + "/outside.txt") == bytes("stays as it is: \(world.old)\n"))
        }
    }

    @Test("A copy that is there already is patched where it is")
    func patchesInPlace() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            // With a destination in the way nothing is done.
            try makeFolder(world.newBuild)
            #expect(throws: PorterError.self) { try world.relocation().run() }
            #expect(try FileManager.default.contentsOfDirectory(atPath: world.newBuild).isEmpty)
            try FileManager.default.removeItem(atPath: world.newBuild)

            try FileManager.default.copyItem(atPath: world.oldBuild, toPath: world.newBuild)
            let report = try world.relocation(clones: false, alignsSourceTimes: false, keepsLogs: true).run()
            #expect(report.isComplete)
            #expect(report.recomputedSignatures == 7)
            #expect(try contents(of: world.newBuild + "/notes.txt") == bytes(world.notes(world.new)))
            #expect(
                try buildRules(in: world.newBuild + "/out/Intermediates.noindex/XCBuildData/build.db")
                    == world.expectedRules())
            // The log stays, with the path replaced that is written in it as text.
            #expect(
                try contents(of: world.newBuild + "/Logs/Build/build.log") == bytes("a log that names \(world.new)\n"))
            // The sources keep their own times.
            #expect(try FileState(world.new + "/Sources/main.c").modified == [1_650_000_000, 123_456_789])
            #expect(try FileState(world.new + "/Sources").modified == [1_650_000_100, 123_456_789])
            #expect(report.notes == [])
        }
    }

    @Test("Paths of different lengths, and a build folder that is not there, are errors")
    func refuses() throws {
        try withScratchFolder { root in
            var world = World(root: root)
            try world.make()
            world.newName = "AppBB"
            try makeFolder(world.new)
            #expect(throws: PorterError.self) { try world.relocation() }

            world.newName = "AppB"
            #expect(throws: PorterError.self) {
                try Relocation(
                    oldWorktree: world.old, newWorktree: world.new, oldBuildFolder: world.old + "/.other",
                    newBuildFolder: world.new + "/.other"
                ).run()
            }
            #expect(!exists(world.new + "/.other"))
            // A build folder with a path of another length is refused as well.
            #expect(throws: PorterError.self) {
                try Relocation(
                    oldWorktree: world.old, newWorktree: world.new, oldBuildFolder: world.oldBuild,
                    newBuildFolder: world.new + "/.build-2")
            }
        }
    }

    @Test("Paths of one length but different depths are errors, not traps")
    func refusesAnotherDepth() throws {
        try withScratchFolder { root in
            let old = root + "/aaa/main_0000000000", new = root + "/b/b/work_0000000000"
            let oldCache = root + "/cache/main_0000000000", newCache = root + "/cache/work_0000000000"
            for folder in [old, new, oldCache, newCache] { try makeFolder(folder) }
            #expect(throws: PorterError.self) {
                try Relocation(
                    oldWorktree: old, newWorktree: new, oldBuildFolder: oldCache, newBuildFolder: newCache,
                    clones: false)
            }
            // The same in a folder outside the worktree and the build folder.
            let checkout = root + "/work/main_0000000000", copy = root + "/work/work_0000000000"
            for folder in [checkout, copy] { try makeFolder(folder) }
            #expect(throws: PorterError.self) {
                try Relocation(
                    oldWorktree: checkout, newWorktree: copy, oldBuildFolder: oldCache, newBuildFolder: newCache,
                    otherFolders: [(old: old, new: new)], clones: false)
            }
        }
    }

    @Test("A checkout with a space in its path is replaced as file lists write it, and a list left as it was is found")
    func replacesShellSpelling() throws {
        try withScratchFolder { root in
            // Under other folders of one length, with a name that is not distinctive.
            let old = root + "/old checkouts/App", new = root + "/new checkouts/App"
            for checkout in [old, new] { try write("let x = 1\n", to: checkout + "/Sources/main.swift") }
            func spelled(_ path: String) -> String { path.replacingOccurrences(of: " ", with: "\\ ") }
            let list = "/out/App.build/Objects-normal/arm64/App.SwiftFileList"
            let dependencies = "/out/App.build/Objects-normal/arm64/main.d"
            try write(spelled(old) + "/Sources/main.swift\n", to: old + "/.build" + list)
            try write("main.o : " + spelled(old) + "/Sources/main.swift\n", to: old + "/.build" + dependencies)
            try write("unchanged\n", to: old + "/.build/out/other.txt")

            let report = try Relocation(
                oldWorktree: old, newWorktree: new, oldBuildFolder: old + "/.build", newBuildFolder: new + "/.build",
                alignsSourceTimes: false, refreshesModules: false
            ).run()
            #expect(report.isComplete)
            #expect(try contents(of: new + "/.build" + list) == bytes(spelled(new) + "/Sources/main.swift\n"))
            #expect(
                try contents(of: new + "/.build" + dependencies)
                    == bytes("main.o : " + spelled(new) + "/Sources/main.swift\n"))

            // The check finds that spelling as well, and so does a search without a relocation.
            try FileManager.default.removeItem(atPath: new + "/.build")
            try FileManager.default.copyItem(atPath: old + "/.build", toPath: new + "/.build")
            let locked = new + "/.build" + list
            #expect(chflags(locked, UInt32(UF_IMMUTABLE)) == 0)
            defer { chflags(locked, 0) }
            let again = try Relocation(
                oldWorktree: old, newWorktree: new, oldBuildFolder: old + "/.build", newBuildFolder: new + "/.build",
                clones: false, alignsSourceTimes: false, refreshesModules: false
            ).run()
            #expect(again.leftovers == [locked])
            #expect(BuildFolder.files(in: new + "/.build", mentioning: [old]) == [locked])
        }
    }

    @Test("A file that cannot be written is named among what is left")
    func reportsLeftovers() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            try FileManager.default.copyItem(atPath: world.oldBuild, toPath: world.newBuild)
            // A file the system lets nobody change.
            let locked = world.newBuild + "/out/escaped.json"
            #expect(chflags(locked, UInt32(UF_IMMUTABLE)) == 0)
            defer { chflags(locked, 0) }

            let report = try world.relocation(clones: false).run()
            #expect(!report.isComplete)
            #expect(report.leftovers == [locked])
            #expect(report.notes.count == 2)
            #expect(report.summary.contains("1 files still mention an old path"))
            #expect(try contents(of: locked) == bytes(world.escaped(world.old)))
            // Everything else is done.
            #expect(try contents(of: world.newBuild + "/notes.txt") == bytes(world.notes(world.new)))
            #expect(report.recomputedSignatures == 7)
        }
    }

    @Test("The caller hears each step and how many of its files are done")
    func reportsProgress() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            let heard = Heard()
            let report = try world.relocation().run(progress: { heard.append($0, $1, $2) })
            #expect(report.isComplete)
            let steps = heard.all.map(\.step)
            for step in ["clone", "files", "source times", "signatures", "modules", "index", "leftovers"] {
                #expect(steps.contains(step))
            }
            #expect(steps.firstIndex(of: "clone")! < steps.firstIndex(of: "files")!)
            #expect(steps.firstIndex(of: "files")! < steps.firstIndex(of: "leftovers")!)
            let files = heard.all.filter { $0.step == "files" }
            #expect(files.first?.completed == 0)
            #expect(files.last.map { $0.completed == $0.total && $0.completed > 0 } == true)
        }
    }

    @Test("A run retains a raise between phases, restores caller QoS, and finishes its handle")
    func finishesPriority() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let thread = Thread {
                defer { continuation.resume() }
                do {
                    try Self.checkFinishedPriority()
                } catch {
                    Issue.record(error)
                }
            }
            thread.qualityOfService = .background
            thread.start()
        }
    }

    private static func checkFinishedPriority() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            let priority = RelocationPriority(qos: .background, maximumWorkers: 1)
            #expect(pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, -5) == 0)
            var relativePriority: Int32 = 0
            var original = qos_class_self()
            #expect(pthread_get_qos_class_np(pthread_self(), &original, &relativePriority) == 0)
            #expect(relativePriority == -5)
            let report = try world.relocation().run(
                priority: priority,
                progress: { step, _, _ in
                    if step == "files" { priority.raise(to: .userInitiated) }
                    if step == "source times" {
                        #expect(qos_class_self() == QOS_CLASS_USER_INITIATED)
                    }
                })
            #expect(report.isComplete)
            var restored = qos_class_self()
            #expect(pthread_get_qos_class_np(pthread_self(), &restored, &relativePriority) == 0)
            #expect(restored == original)
            #expect(relativePriority == -5)
            priority.raise(to: .userInteractive)
            #expect(priority.qos == .userInitiated)

            let cancelled = RelocationPriority(qos: .background)
            #expect(throws: CancellationError.self) {
                try world.relocation().run(priority: cancelled, isCancelled: { true })
            }
            cancelled.raise(to: .userInitiated)
            #expect(cancelled.qos == .background)
            #expect(pthread_get_qos_class_np(pthread_self(), &restored, &relativePriority) == 0)
            #expect(restored == original)
            #expect(relativePriority == -5)
        }
    }

    @Test("A cancelled relocation stops before the files it has not begun and throws")
    func cancels() throws {
        try withScratchFolder { root in
            let world = World(root: root)
            try world.make()
            let heard = Heard()
            // Cancelled as the files are about to be patched, after the clone.
            #expect(throws: CancellationError.self) {
                try world.relocation().run(
                    isCancelled: { heard.all.contains { $0.step == "files" } },
                    progress: { heard.append($0, $1, $2) })
            }
            #expect(!heard.all.contains { $0.step == "leftovers" })
            // The clone is there for the caller to remove, and none of its files was patched.
            #expect(try contents(of: world.newBuild + "/notes.txt") == bytes(world.notes(world.old)))

            // Cancelled before it begins, nothing is cloned.
            try FileManager.default.removeItem(atPath: world.newBuild)
            #expect(throws: CancellationError.self) { try world.relocation().run(isCancelled: { true }) }
            #expect(!exists(world.newBuild))
        }
    }
}

/// What a relocation told its caller, from whichever thread it did.
private final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(step: String, completed: Int, total: Int?)] = []

    func append(_ step: String, _ completed: Int, _ total: Int?) {
        lock.withLock { calls.append((step, completed, total)) }
    }

    var all: [(step: String, completed: Int, total: Int?)] { lock.withLock { calls } }
}
