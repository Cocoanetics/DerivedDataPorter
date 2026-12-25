import Foundation

/// One relocation of a build folder from worktree A to worktree B.
///
///     let report = try Relocation(
///         oldWorktree: seed, newWorktree: checkout,
///         oldBuildFolder: seed + "/.build", newBuildFolder: checkout + "/.build"
///     ).run()
///
/// `run()` blocks and shares a bounded worker pool with other relocations, so call it off the main actor. When it
/// throws, including when it was cancelled, remove the new build folder and build from nothing.
public struct Relocation: Sendable {
    let oldWorktree: String
    let newWorktree: String
    let oldDerivedData: String
    let newDerivedData: String
    let clones: Bool
    let alignsSourceTimes: Bool
    let keepsLogs: Bool
    let refreshesModules: Bool
    let verifiesAll: Bool
    let mapping: PathMapping
    /// How many of the mapping's pairs are paths of folders: the worktree, the build folder and
    /// the other folders. The pairs after them are names.
    private let movedPaths: Int
    private let oldFolder: String
    private let newFolder: String

    /// Resolves the paths and fails if a pair differs in length.
    ///
    /// - Parameters:
    ///   - oldWorktree: The checkout the build folder was built from.
    ///   - newWorktree: The checkout that will use the clone.
    ///   - oldBuildFolder: Xcode's DerivedData folder or the scratch folder of `swift build`.
    ///   - newBuildFolder: Where to create the clone; must not exist unless `clones` is false.
    ///   - otherFolders: Folders outside the worktree and the build folder that the build folder
    ///     names and that have another path for the new worktree, such as the second folder Xcode
    ///     keeps for a package. Their paths are replaced; the folders themselves are not touched.
    ///   - clones: Pass false if `newBuildFolder` already is a copy of `oldBuildFolder`.
    ///   - alignsSourceTimes: Give files in the new worktree that are identical to the old one
    ///     the old modification time, which build records are keyed on.
    ///   - keepsLogs: Keep the build logs, which cannot be patched.
    ///   - refreshesModules: Give Swift modules the module names of the new paths, which runs the
    ///     Swift compiler the folder was built with once per target. Without it, the first edit of a
    ///     target recompiles every target that imports it; see Docs/Modules.md.
    ///   - verifiesAll: Read every file that was patched or changed in the final check for old
    ///     paths. Without it, a patched file is only looked at around the places where a seed index
    ///     or the scan that patched it found a path may begin, right after it is patched.
    public init(
        oldWorktree: String, newWorktree: String, oldBuildFolder oldDerivedData: String,
        newBuildFolder newDerivedData: String, otherFolders: [(old: String, new: String)] = [],
        clones: Bool = true, alignsSourceTimes: Bool = true, keepsLogs: Bool = false,
        refreshesModules: Bool = true, verifiesAll: Bool = false
    ) throws {
        // A destination may not exist yet, so only its parent can be resolved.
        func canonicalDestination(_ path: String) -> String {
            let destination = URL(fileURLWithPath: path).standardizedFileURL
            return canonicalPath(destination.deletingLastPathComponent().path) + "/" + destination.lastPathComponent
        }
        self.oldWorktree = canonicalPath(oldWorktree)
        self.newWorktree = canonicalPath(newWorktree)
        self.oldDerivedData = canonicalPath(oldDerivedData)
        self.newDerivedData = canonicalDestination(newDerivedData)
        let folders = PathMapping.folderPairs(
            [(self.oldWorktree, self.newWorktree), (self.oldDerivedData, self.newDerivedData)]
                + otherFolders.map { (canonicalPath($0.old), canonicalDestination($0.new)) })
        movedPaths = folders.count
        self.clones = clones
        self.alignsSourceTimes = alignsSourceTimes
        self.keepsLogs = keepsLogs
        self.refreshesModules = refreshesModules
        self.verifiesAll = verifiesAll
        let oldFolder = URL(fileURLWithPath: self.oldWorktree).lastPathComponent
        let newFolder = URL(fileURLWithPath: self.newWorktree).lastPathComponent
        // A distinctive folder name is replaced wherever it stands. That covers every place in
        // which a plain one is replaced, and each pattern less is one search less through every file.
        // What stands beside the checkout under a longer name keeps that name, in a path or alone.
        let beside = folders[0].siblings
        let distinctive = PathMapping.distinctiveNamePairs(
            oldFolder: oldFolder, newFolder: newFolder, siblings: beside)
        let identity = PathMapping.packageIdentityPairs(oldFolder: oldFolder, newFolder: newFolder, siblings: beside)
        mapping = try PathMapping(
            pairs: folders + (distinctive.isEmpty ? identity : distinctive),
            ancestors: PathMapping.ancestorPairs(oldWorktree: self.oldWorktree, newWorktree: self.newWorktree),
            oldFolder: oldFolder, newFolder: newFolder)
        self.oldFolder = oldFolder
        self.newFolder = newFolder
    }

    /// Index an immutable seed before publishing it. Use a representative destination with
    /// the same slot layout; a consumer with additional patterns safely falls back to scanning.
    /// Keep the index outside the build tree and pin the seed while capturing and consuming it.
    public func prepareIndex(at url: URL) throws {
        var mapping = mapping
        let folders = intermediatesFolders(at: oldDerivedData)
        mapping.hashes = Relocator.pathHashes(in: folders, mapping: mapping, readOnly: true)
        // What the patch step replaces and what the final check looks for.
        let packed =
            PackedStrings.patterns(for: mapping.pairs.filter { $0.old != $0.new })
            + PackedStrings.patterns(finding: Array(mapping.pairs.prefix(movedPaths)))
        let index = ScanIndex.capture(
            root: oldDerivedData, patterns: mapping.bytePatterns, hashes: mapping.hashes, packed: packed)
        try index.encoded().write(to: url, options: .atomic)
    }

    // The steps depend on their order, and each is told to the caller and can be cancelled before it begins.
    // swiftlint:disable function_body_length
    /// Clones and patches the build folder. Throws a `PorterError` if the destination exists or
    /// the folder cannot be copied; everything it merely could not reproduce is in the report.
    ///
    /// - Parameters:
    ///   - priority: Optional mutable QoS and worker cap for this run. Use a fresh handle per run.
    ///     Raises take effect between chunks; the calling thread's original QoS is restored on return.
    ///   - indexURL: A seed index written by `prepareIndex(at:)` for the old build folder.
    ///   - isCancelled: Asked between the steps and between the files of a step, from any thread and
    ///     often, so it should be quick. Once it returns true, `run()` throws `CancellationError`
    ///     soon after: a file, a database or a compiler run that has begun is finished first. The
    ///     new build folder is left half patched then, as after any other error.
    ///   - progress: Told the step that begins, with no total, and for the steps that go through
    ///     files how many of them are done of how many. It is called from the thread the step runs
    ///     on, one call at a time, so it should be quick as well.
    public func run(
        indexAt indexURL: URL? = nil, priority: RelocationPriority? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        progress: @escaping @Sendable (_ step: String, _ completed: Int, _ total: Int?) -> Void = { _, _, _ in }
    ) throws -> Report {
        var originalRelativePriority: Int32 = 0
        var originalQoS = qos_class_self()
        pthread_get_qos_class_np(pthread_self(), &originalQoS, &originalRelativePriority)
        if let priority { pthread_set_qos_class_self_np(priority.qos.rawValue, 0) }
        defer {
            priority?.finish()
            if priority != nil { pthread_set_qos_class_self_np(originalQoS, originalRelativePriority) }
        }
        let monitor = Monitor(isCancelled: isCancelled, progress: progress, scheduling: priority)
        var report = Report()
        let start = Date()
        try monitor.checkCancellation()
        if clones {
            monitor.progress("clone", 0, nil)
            guard !FileManager.default.fileExists(atPath: newDerivedData) else {
                throw PorterError("\(newDerivedData) already exists; remove it or pass --in-place")
            }
            try Relocator.clone(from: oldDerivedData, to: newDerivedData)
        }
        report.cloneDuration = Date().timeIntervalSince(start)
        try monitor.checkCancellation()
        if !keepsLogs {
            // Build logs are compressed, cannot be patched, and are not build inputs.
            for root in buildRoots { try? FileManager.default.removeItem(atPath: root + "/Logs") }
        }

        let patchStart = Date()
        let tally = Tally()
        let intermediates = intermediatesFolders(at: newDerivedData)
        monitor.progress("preparing", 0, nil)
        renamePluginOutputs()
        // Read before anything is patched: the build databases still name every file as it was built.
        var mapping = mapping
        mapping.hashes = Relocator.pathHashes(in: intermediates, mapping: mapping)
        var stepStart = Date()
        func begin(_ step: String) throws {
            try monitor.checkCancellation()
            priority?.applyToCaller()
            monitor.progress(step, 0, nil)
        }
        func finish(_ step: String) {
            report.stepDurations.append((step, Date().timeIntervalSince(stepStart)))
            stepStart = Date()
        }
        try begin("headers")
        let buildData = intermediates.map { $0 + "/XCBuildData" }
        // Before anything is patched as well: a folder's number is checked against the command
        // line it was computed from.
        let headers = PrecompiledHeaders.folders(buildData: buildData, mapping: mapping)
        report.headers.unexplained = headers.unexplained
        let renumbered = PrecompiledHeaders.replacements(
            for: PrecompiledHeaders.rename(headers.folders, outcome: &report.headers))
        mapping.folderNumbers = renumbered.patterns
        mapping.resizedFolders = renumbered.resized
        if !headers.folders.isEmpty || headers.unexplained > 0 { finish("headers") }
        try begin("listing")
        let index = indexURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? ScanIndex(data: $0) }
        // The one walk through the folder. Each step below that renames, adds or removes something
        // notes it in the listing, so that the steps after it need not walk the folder again. At the
        // same time the seed is walked, after the clone, for the files that are still as indexed.
        // What was cloned just now has never run. A folder that was there already may have. An index
        // that misses a pattern is not used, and the seed is not walked for it.
        let indexed = mapping.bytePatterns + mapping.hashes.patterns
        let validating = clones ? index.flatMap { $0.supports(indexed) ? $0 : nil } : nil
        let listed = Slots<TreeListing>(count: 1)
        let validated = Slots<ScanIndex>(count: 1)
        // Each walk takes a place of the relocation: under a cap of one they run one after the other.
        DispatchQueue.concurrentPerform(iterations: validating == nil ? 1 : 2) { walk in
            let run = {
                if walk == 0 {
                    listed.set(0, TreeListing(root: newDerivedData))
                } else if let validating {
                    validated.set(0, validating.validated(against: oldDerivedData))
                }
            }
            if let priority { priority.withPlace(run) } else { run() }
        }
        let listing = listed.all[0] ?? TreeListing(root: newDerivedData)
        finish("listing")
        try begin("caches")
        let dropped = IndexStoreRelocator.dropCaches(
            root: newDerivedData, mapping: mapping, listing: listing, scheduling: priority)
        finish("caches")
        try monitor.checkCancellation()
        // The check looks for the paths themselves, absolute, relative to a folder above them, as
        // file lists write them and packed, which is what it promises, not for the shorter
        // patterns derived from them.
        let moved = Array(mapping.pairs.prefix(movedPaths))
        let searched = PathMapping.patterns(finding: moved) + mapping.relativePatterns + mapping.escapedPatterns
        let packed = PackedStrings.patterns(finding: moved)
        let packedHitsHold = index?.supports(packed: packed) == true
        // Where the index recorded every place a searched path can stand, or the scan that patched
        // a file passed them, the patched files are looked at only there, right after each is patched.
        let patched = Relocator.patchTree(
            at: newDerivedData, mapping: mapping, tally: tally, renewingSignedCode: !clones,
            index: validated.all[0], sourceRoot: oldDerivedData, listing: listing,
            check: verifiesAll
                ? nil : Relocator.RecordedCheck(patterns: searched, packed: packed, packedHitsHold: packedHitsHold),
            monitor: monitor)
        finish("files")
        try monitor.checkCancellation()
        if alignsSourceTimes {
            // Before the modules: a module is only emitted again if its sources are as they were built.
            Relocator.syncSourceTimes(from: oldWorktree, to: newWorktree, tally: tally, monitor: monitor)
            finish("source times")
            try monitor.checkCancellation()
        }
        for folder in buildData {
            // Before the signatures: a rule is found and signed under the name of its task.
            if !mapping.resizedFolders.isEmpty {
                try begin("headers")
                report.headers.notes += PrecompiledHeaders.rewrite(buildData: folder, mapping: mapping)
                finish("headers")
            }
            try begin("plugins")
            let customTasks = try CustomTaskName.relocate(buildData: folder, mapping: mapping)
            mapping.taskHashes += customTasks.hashes
            report.customTasks.add(customTasks.outcome)
            finish("plugins")
        }
        // Each build folder has a database and driver records of its own: they are signed at once.
        let signing = mapping
        try begin("signatures")
        let signatures = try Self.eachAtOnce(buildData, priority: priority) { folder in
            try SignatureRelocator.relocate(buildData: folder, mapping: signing, scheduling: priority)
        }
        for outcome in signatures { report.signatures.add(outcome) }
        finish("signatures")
        try begin("swift driver")
        let records = try Self.eachAtOnce(buildData, priority: priority) {
            SwiftDriverRecord.relocate(buildData: $0, mapping: signing)
        }
        for outcome in records { report.buildRecords.add(outcome) }
        finish("swift driver")
        try begin("plugins")
        report.plugins = PluginRecord.relocate(root: newDerivedData, mapping: mapping)
        finish("plugins")
        if refreshesModules {
            try begin("modules")
            let mapping = mapping
            report.modules = ModuleRelocator.relocate(
                buildData: buildData, root: newDerivedData, oldPath: { mapping.reversing(in: $0) },
                listing: listing, scheduling: priority, isCancelled: isCancelled)
            try monitor.checkCancellation()
            report.stepDurations += report.modules.durations.map { ("modules: " + $0.part, $0.duration) }
            stepStart = Date()
        }
        try begin("index")
        report.index = IndexStoreRelocator.relocate(
            root: newDerivedData, mapping: mapping, outcome: dropped, listing: listing, scheduling: priority,
            isCancelled: isCancelled)
        finish("index")
        try begin("directories")
        report.restoredDirectoryTimes = Relocator.restoreDirectoryTimes(
            from: oldDerivedData, to: newDerivedData, mapping: mapping, listing: listing, scheduling: priority)
        finish("directories")
        try monitor.checkCancellation()
        report.patchDuration = Date().timeIntervalSince(patchStart)

        // A patched file that is still as it was when it was checked is not read again.
        report.leftovers = Relocator.leftovers(
            at: newDerivedData, patterns: searched, packed: packed, untouched: patched.untouched,
            recorded: patched.recorded, reach: patched.reach,
            packedHitsHold: packedHitsHold, includesProfiles: false,
            scanTally: tally, listing: listing, monitor: monitor)
        finish("leftovers")
        try monitor.checkCancellation()
        report.tally = tally
        // SDK modules inside the folder get names that hash its path; see Docs/Modules.md.
        report.refreshedModules = refreshesModules
        report.hasPrivateSDKModules = hasPrivateSDKModules(intermediates: intermediates)
        report.totalDuration = Date().timeIntervalSince(start)
        return report
    }
    // swiftlint:enable function_body_length
}

extension Relocation {
    /// The build folders inside the relocated folder: itself, and a `DerivedData` folder in it.
    /// MissionControl, for one, keeps Xcode's DerivedData inside the scratch folder of `swift build`.
    /// Each can hold a second build folder, `Index.noindex`, in which Xcode builds what its editor
    /// and its index need: modules of the targets a file depends on, and macros.
    private var buildRoots: [String] {
        [newDerivedData, newDerivedData + "/DerivedData"].flatMap { [$0, $0 + "/Index.noindex"] }
    }

    /// Where the build systems keep their intermediate files and their own records.
    ///
    /// Xcode's DerivedData has them under `Build`; the scratch folder of `swift build`, which uses
    /// the same build engine, has them under `out`.
    private func intermediatesFolders(at root: String) -> [String] {
        let roots = [root, root + "/DerivedData"].flatMap { [$0, $0 + "/Index.noindex"] }
        return roots.flatMap { root in ["Build", "out"].map { root + "/" + $0 + "/Intermediates.noindex" } }
            .filter { FileManager.default.fileExists(atPath: $0 + "/XCBuildData") }
    }

    /// `body` for each of `folders` at once, on threads outside the scan pool so that the pool
    /// still spreads the work inside each of them; the results in the order of `folders`, or the
    /// first error.
    ///
    /// Each folder takes a place of `priority` for its thread, so that its cap holds for all of
    /// them together: under a cap of one they run one after another.
    static func eachAtOnce<Result>(
        _ folders: [String], priority: RelocationPriority?, _ body: @escaping @Sendable (String) throws -> Result
    ) throws -> [Result] {
        let results = Slots<Swift.Result<Result, any Error>>(count: folders.count)
        DispatchQueue.concurrentPerform(iterations: folders.count) { index in
            let run = { Swift.Result { try body(folders[index]) } }
            let result = priority.map { $0.withPlace(run) } ?? run()
            results.set(index, result)
        }
        return try results.all.compactMap { try $0?.get() }
    }

    /// Whether a build keeps its SDK modules inside the build folder, which makes their names hash its path.
    private func hasPrivateSDKModules(intermediates: [String]) -> Bool {
        intermediates.contains {
            let products = ($0 as NSString).deletingLastPathComponent
            let root =
                (products as NSString).lastPathComponent == "Build"
                ? (products as NSString).deletingLastPathComponent : products
            return FileManager.default.fileExists(atPath: root + "/SDKExplicitPrecompiledModules")
        }
    }

    /// The folders that the build tool plugins of a root package write to are named after the
    /// package's identity, which is the name of the checkout folder in lowercase: Xcode's
    /// `BuildToolPluginIntermediates/<identity>.output` and `plugins/outputs/<identity>` of
    /// `swift build`.
    ///
    /// Each is renamed in the spelling it has. A volume that ignores case would find the folder
    /// under the checkout's own spelling as well, but the sandbox of a plugin's command names the
    /// folder as the volume spells it, and that name is part of the task's hash.
    private func renamePluginOutputs() {
        guard oldFolder != newFolder else { return }
        var parents: [(path: String, suffix: String)] = []
        for root in buildRoots {
            parents.append((root + "/" + PathMapping.swiftBuildPluginOutputs + "/", ""))
            for products in ["Build", "out"] {
                let intermediates = root + "/" + products + "/Intermediates.noindex/"
                parents.append((intermediates + PathMapping.pluginOutputParent + "/", PathMapping.pluginOutputSuffix))
            }
        }
        let spellings: [(String) -> String] = [{ $0 }, { $0.lowercased() }]
        for (parent, suffix) in parents {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [] {
                guard let spell = spellings.first(where: { name == $0(oldFolder) + suffix }) else { continue }
                try? FileManager.default.moveItem(atPath: parent + name, toPath: parent + spell(newFolder) + suffix)
            }
        }
    }
}

extension Relocation {
    /// What a relocation did, and what it could not do.
    public struct Report: Sendable {
        /// Bytes searched for plain path patterns during patching and final verification.
        /// Does not include SQLite queries, packed decoding, or seed index preparation.
        public var scannedBytes: Int { tally["scannedBytes"] }
        public var patchedFiles: Int { tally["patchedFiles"] }
        /// Files a seed index showed to hold no old path, which were not opened.
        public var indexedFiles: Int { tally["indexedFiles"] }
        /// Files patched only at the places a seed index recorded, without a scan.
        public var recordedFiles: Int { tally["recordedFiles"] }

        /// Signatures and hashes that were recomputed for the new paths.
        public var recomputedSignatures: Int { signatures.rewritten + buildRecords.rewritten }

        /// Build tasks that will run again in the new location, counted by the tool that runs
        /// them, because the stored signature could not be reproduced.
        public var tasksThatRunAgain: [String: Int] {
            var result = signatures.unexplained
            if buildRecords.unexplained > 0 { result["swift-driver", default: 0] += buildRecords.unexplained }
            if customTasks.unexplained > 0 { result["custom-task", default: 0] += customTasks.unexplained }
            if headers.unexplained > 0 { result["precompiled-header", default: 0] += headers.unexplained }
            return result
        }

        /// Swift targets whose module still records module names of the old paths, counted by the
        /// reason. Editing such a target recompiles every target that imports it.
        public var modulesLeftAlone: [String: Int] { modules.skipped.mapValues(\.count) }

        /// Things that went wrong with single files or targets; the relocation carried on.
        public var notes: [String] { tally.notes + headers.notes + modules.notes }

        /// Whether no file mentions an old path any more. Two things are left out: profiles,
        /// which have to keep the names they were written with (`untouchedProfiles`), and
        /// coverage data that could not be written again (`staleCoverageData`).
        public var isComplete: Bool { leftovers.isEmpty }

        /// Lists of source files in coverage data that name the new paths now.
        public var rewrittenCoverageLists: Int { tally["coverageLists"] }

        /// Lists of source files that had no room for the new paths, and images whose coverage
        /// data is not laid out as expected. A coverage report lists their source files under
        /// the old paths until they are compiled again.
        public var staleCoverageData: Int { tally["coverageListsKept"] + tally["coverageUnknown"] }

        /// Profiles (`.profraw`, `.profdata`). They are left as they are: a profile finds a
        /// function by its name, and the name of a function that is private to its file begins
        /// with the path the file had when it was compiled.
        public var untouchedProfiles: Int { tally["profiles"] }

        public internal(set) var cloneDuration: TimeInterval = 0
        public internal(set) var patchDuration: TimeInterval = 0
        public internal(set) var totalDuration: TimeInterval = 0
        /// How long each step took, in the order they ran; a step that ran twice is listed twice.
        public internal(set) var stepDurations: [(step: String, duration: TimeInterval)] = []
        var tally = Tally()
        var signatures = SignatureRelocator.Outcome()
        var buildRecords = SwiftDriverRecord.Outcome()
        var plugins = PluginRecord.Outcome()
        var customTasks = CustomTaskName.Outcome()
        var headers = PrecompiledHeaders.Outcome()
        var modules = ModuleRelocator.Outcome()
        var refreshedModules = false
        var index = IndexStoreRelocator.Outcome()
        var restoredDirectoryTimes = 0
        /// Files that still mention an old path.
        public internal(set) var leftovers: [String] = []
        var hasPrivateSDKModules = false

        /// A table of what was done, one row per step.
        public var summary: String {
            func milliseconds(_ duration: TimeInterval) -> String { String(format: "%.0f ms", duration * 1000) }
            func row(_ label: String, _ text: String) -> String {
                label.padding(toLength: 13, withPad: " ", startingAt: 0) + text
            }

            let unexplained = signatures.unexplained.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }
            let leftAlone = modules.skipped.sorted { $0.key < $1.key }.map { reason, names in
                "\(names.count) \(reason) (" + names.sorted().prefix(3).joined(separator: ", ")
                    + (names.count > 3 ? ", …)" : ")")
            }
            let notNeeded = [
                modules.dependencies == 0 ? nil : "\(modules.dependencies) of dependencies",
                modules.unimported == 0 ? nil : "\(modules.unimported) that no target imports",
            ].compactMap { $0 }
            let moduleSummary =
                !refreshedModules
                ? "left as they are"
                : modules.targets == 0
                    ? "no Swift targets with explicit modules"
                    : "\(modules.refreshed) of \(modules.targets) Swift modules emitted again"
                        + (modules.fromOldSources == 0
                            ? "" : " (\(modules.fromOldSources) from sources of the old worktree)")
                        + (modules.patched == 0 ? "" : ", \(modules.patched) given the new names in place")
                        + ", \(modules.unchanged) unchanged, \(modules.renamedModules) precompiled modules renamed"
                        + (modules.derivedMaps == 0
                            ? "" : " (\(modules.derivedMaps) module maps derived without the driver)")
                        + (notNeeded.isEmpty ? "" : "; not needed: " + notNeeded.joined(separator: ", "))
                        + (leftAlone.isEmpty ? "" : "; left alone: " + leftAlone.joined(separator: ", "))
            var lines = [
                row("clone", milliseconds(cloneDuration)),
                row(
                    "patch",
                    "\(milliseconds(patchDuration))  \(tally["patchedFiles"]) of \(tally["scannedFiles"]) files, "
                        + "\(tally["replacements"]) replacements, \(tally["patchedSymlinks"]) symlinks, "
                        + "\(tally["databases"]) SQLite databases, \(tally["resignedFiles"]) code signatures"
                        + (tally["renewedFiles"] == 0 ? "" : " (\(tally["renewedFiles"]) in a new file)")
                        + (tally["nameTables"] == 0 ? "" : ", \(tally["nameTables"]) debug name tables")
                        + (tally["staleNameTables"] == 0
                            ? "" : " (\(tally["staleNameTables"]) more not reproducible)")
                        + (tally["renamedFiles"] == 0 ? "" : ", \(tally["renamedFiles"]) files renamed")),
                row(
                    "signatures",
                    "\(signatures.rewritten) rule signatures recomputed"
                        + (unexplained.isEmpty ? "" : "; not reproducible: " + unexplained.joined(separator: ", "))),
                row(
                    "swift driver",
                    "\(buildRecords.rewritten) build records rehashed"
                        + (buildRecords.unexplained == 0 ? "" : ", \(buildRecords.unexplained) not reproducible")),
                row("modules", moduleSummary),
            ]
            if plugins.rewritten + plugins.unexplained + customTasks.renamed + customTasks.unexplained > 0 {
                lines.append(
                    row(
                        "plugins",
                        "\(plugins.rewritten) compile records rehashed"
                            + (plugins.unexplained == 0 ? "" : ", \(plugins.unexplained) not reproducible")
                            + (customTasks.renamed == 0 ? "" : ", \(customTasks.renamed) build commands renamed")
                            + (customTasks.unexplained == 0
                                ? "" : ", \(customTasks.unexplained) build commands not reproducible")))
            }
            if headers.renamed + headers.unexplained > 0 {
                lines.append(
                    row(
                        "headers",
                        "\(headers.renamed) folders of precompiled headers renamed"
                            + (headers.resized == 0
                                ? "" : " (\(headers.resized) to a number of another length, linked from the old one)")
                            + (headers.unexplained == 0 ? "" : ", \(headers.unexplained) not reproducible")))
            }
            lines += [
                row(
                    "index",
                    "\(index.renamedUnits) units renamed, "
                        + (index.linkedUnits == 0 ? "" : "\(index.linkedUnits) further names of module units, ")
                        + "\(index.unexplainedUnits) not re-derivable, "
                        + "\(index.removedDatabases) derived databases and "
                        + "\(index.removedCachedModules) of \(index.removedCachedModules + index.keptCachedModules) "
                        + "cached modules dropped"
                ),
                row("directories", "\(restoredDirectoryTimes) modification times restored"),
                row(
                    "source times",
                    "\(tally["sourcesSynced"]) aligned, \(tally["sourcesDiffering"]) differing, "
                        + "\(tally["sourcesOnlyInNew"]) only in new worktree"
                        + (tally["gitIndexesRefreshed"] == 0 ? "" : ", git index refreshed")),
                row("leftovers", "\(leftovers.count) files still mention an old path"),
            ]
            lines += leftovers.prefix(20).map { "  \($0)" }
            if tally["coverageLists"] + staleCoverageData + untouchedProfiles + tally["coveragePlainNames"] > 0 {
                let stale = [
                    tally["coverageListsKept"] == 0 ? nil : "\(tally["coverageListsKept"]) lists without room for it",
                    tally["coverageUnknown"] == 0 ? nil : "\(tally["coverageUnknown"]) images in an unknown form",
                ].compactMap { $0 }
                lines.append(
                    row(
                        "coverage",
                        "\(tally["coverageLists"]) lists of source files rewritten in \(tally["coverageFiles"]) files"
                            + (stale.isEmpty ? "" : "; not rewritten: " + stale.joined(separator: ", "))
                            + (untouchedProfiles == 0 ? "" : "; \(untouchedProfiles) profiles left as they are")))
                if !stale.isEmpty {
                    lines += [
                        "  note: A coverage report lists the source files of what was not rewritten under their",
                        "        old paths until they are compiled again.",
                    ]
                }
                let plainNames = tally["coveragePlainNames"]
                if plainNames > 0 {
                    lines += [
                        "  note: \(plainNames) files hold the names of functions uncompressed. They keep the old",
                        "        paths, which a profile finds the functions by, and are among the leftovers.",
                    ]
                }
            }
            lines += notes.prefix(20).map { "  note: \($0)" }
            if !modules.skipped.isEmpty {
                lines += [
                    "  note: The modules left alone record module names of the old paths. Editing one of those",
                    "        targets recompiles every target that imports it; see Docs/Modules.md.",
                ]
            } else if !refreshedModules, hasPrivateSDKModules {
                lines += [
                    "  note: SDK modules live inside this build folder, so their names depend on its path. The",
                    "        first edit of a target rebuilds them and recompiles every target that imports it.",
                ]
            }
            var perStep: [(step: String, duration: TimeInterval)] = []
            for (step, duration) in stepDurations {
                if let index = perStep.firstIndex(where: { $0.step == step }) {
                    perStep[index].duration += duration
                } else {
                    perStep.append((step, duration))
                }
            }
            lines.append(
                row("timing", perStep.map { "\($0.step) \(milliseconds($0.duration))" }.joined(separator: ", ")))
            lines.append(row("total", milliseconds(totalDuration)))
            return lines.joined(separator: "\n")
        }
    }
}
