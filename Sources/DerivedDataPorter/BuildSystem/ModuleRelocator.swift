import Foundation

/// Gives a moved build folder the module names that its new paths produce.
///
/// The Swift driver names every explicitly built module after a hash of its compiler arguments,
/// and those hold paths of the build folder. In a moved folder it computes other names. A Swift
/// module records the names of the modules it was built against, so the next module the driver
/// emits differs from the one on disk, and every target that imports it compiles again.
///
/// This step leaves the folder as the old build would have left it at the new place, without
/// compiling a source file. For every Swift target that can be compiled again it asks the driver
/// which jobs it would run there, or derives that from what it asked for others, and gives the
/// precompiled modules their new names. If another target imports the target's module, the module
/// gets the new names in it, too: written into it by `ModulePatch`, or else by the one job that
/// emits the module. The result goes where the old module is. See Docs/Modules.md.
enum ModuleRelocator {
    struct Outcome {
        /// Swift targets that are built with explicit modules.
        var targets = 0
        /// Targets whose module the compiler emitted again, and that was put in place.
        var refreshed = 0
        /// Targets whose module got the new names written into it, without a compiler run.
        var patched = 0
        /// Targets whose module the move does not change, or that another target with byte for byte
        /// the same module put in place.
        var unchanged = 0
        /// Precompiled modules that got their new name.
        var renamedModules = 0
        /// Targets whose new module map came from the names that driver runs for other targets
        /// found, without a driver run of their own.
        var derivedMaps = 0
        /// Targets whose module was emitted from sources the old worktree still had as they were built.
        var fromOldSources = 0
        /// Targets that are built from files of the build folder alone, which is what the checkouts
        /// of dependencies are, and that import no module of a target outside it. Nobody edits them,
        /// so their modules are never emitted again.
        var dependencies = 0
        /// Targets whose module no other target imports: nothing compiles again when it changes.
        var unimported = 0
        /// Targets left as they were, by reason, with the names of their modules. Editing one
        /// recompiles the targets that import it.
        var skipped: [String: [String]] = [:]
        /// What the compiler said about targets that could not be planned or emitted.
        var notes: [String] = []
        /// How long the parts of the step took, in the order they ran. Modules are emitted while
        /// other targets are still planned; `emitting` is how long that went on after planning.
        var durations: [(part: String, duration: TimeInterval)] = []

        mutating func add(_ other: Outcome) {
            targets += other.targets
            refreshed += other.refreshed
            patched += other.patched
            unchanged += other.unchanged
            renamedModules += other.renamedModules
            derivedMaps += other.derivedMaps
            fromOldSources += other.fromOldSources
            dependencies += other.dependencies
            unimported += other.unimported
            skipped.merge(other.skipped, uniquingKeysWith: +)
            notes += other.notes
            durations += other.durations
        }
    }

    // The four parts of the step in the order they need, each with what the ones before it found.
    // swiftlint:disable cyclomatic_complexity function_body_length
    /// - Parameters:
    ///   - buildData: The already patched `XCBuildData` directories of the build folder. A folder
    ///     may hold the records of two builds, one by Xcode and one by `swift build`.
    ///   - root: The build folder. Nothing outside it is changed for longer than the step runs:
    ///     a directory the build's tasks ran in and the new checkout lacks, such as
    ///     `.swiftpm/xcode` of a package that Xcode built, is made for the compiler to start in
    ///     and removed again.
    ///   - oldPath: Where a file of the new location was when the folder was built.
    ///   - listing: What is below `root`; the modules the step renames are noted in it. Without it
    ///     the step walks the tree.
    ///   - isCancelled: Asked before each compiler run and between the parts. Once it is true, no
    ///     further compiler runs, no module is placed and the outcome is incomplete.
    static func relocate(
        buildData: [String], root: String, oldPath: @escaping @Sendable (String) -> String, listing: TreeListing? = nil,
        scheduling: RelocationPriority? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> Outcome {
        var outcome = Outcome()
        func skip(_ reason: String, _ target: Target) { outcome.skipped[reason, default: []].append(target.name) }
        var partStart = Date()
        func finish(_ part: String) {
            outcome.durations.append((part, Date().timeIntervalSince(partStart)))
            partStart = Date()
        }

        // 1. Which targets the step is for, and what the driver plans for them at the new place.
        // All builds go through each part together.
        var builds: [Build] = []
        var wanted: [(build: Int, target: Target, emits: Bool)] = []
        for folder in buildData {
            let targets = targets(in: folder)
            outcome.targets += targets.count
            guard !targets.isEmpty else { continue }
            guard let build = Build(folder: folder) else {
                targets.forEach { skip("no build database", $0) }
                continue
            }
            let uses = uses(of: targets, root: root, scheduling: scheduling)
            outcome.dependencies += uses.filter { $0 == .none }.count
            for (target, use) in zip(targets, uses) where use != .none {
                wanted.append((builds.count, target, use == .imported))
            }
            builds.append(build)
        }
        let items = wanted
        guard !items.isEmpty else { return outcome }
        let records = builds.map(\.records)

        // A compiler is run where the build runs it. For a package that Xcode builds that is
        // `.swiftpm/xcode` in the checkout, which Xcode makes when it first opens the package and
        // which no new checkout has. A process cannot be started in a directory that is not there,
        // so the step makes it and takes it away again.
        var borrowed: [String] = []
        for directory in Set(items.map(\.target.workingDirectory)).sorted() {
            borrowed += makeMissingDirectories(to: directory, oldPath: oldPath)
        }
        let madeDirectories = borrowed
        defer { for directory in madeDirectories.reversed() { rmdir(directory) } }

        let scratch = FileManager.default.temporaryDirectory.path + "/ddporter-modules-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let launched = builds.contains(where: \.isSwiftBuild) ? launchedSearchPaths(scratch: scratch) : [:]
        let searchPaths = builds.map { $0.isSwiftBuild ? launched : [:] }

        // A driver run costs about a second and a half. A module's new name follows from its old
        // one, and most targets use modules that others use too. So the driver plans the targets
        // whose module the compiler has to emit, and as few others as name every module path the
        // rest use. The rest get their map from what those runs found, or from the driver if that
        // is too little.
        let maps = Slots<OldMap>(count: items.count)
        ScanPool.concurrentPerform(iterations: items.count, scheduling: scheduling) { index in
            guard let path = items[index].target.moduleMaps.first,
                let data = FileManager.default.contents(atPath: path)
            else { return }
            maps.set(index, OldMap(path: path, data: data))
        }
        let oldMaps = maps.all
        let oldNames = oldMaps.map { map in map.map { Set($0.paths.values) } }
        let imports = moduleImports(
            of: zip(items, oldMaps).filter { $0.0.emits }.compactMap { $0.1 }, scheduling: scheduling)
        let sources = Slots<Sources>(count: items.count)
        ScanPool.concurrentPerform(iterations: items.count, scheduling: scheduling) { index in
            guard !isCancelled() else { return }
            let item = items[index]
            // The compiler refuses precompiled modules that do not match, and only its message says
            // which are to be compiled again. So a target that has such modules gets its module job.
            let isSound = oldMaps[index].map { ModuleImports.match($0.clangPaths, imports: imports) } ?? false
            if let found = Sources(
                of: item.target, emits: item.emits, patches: isSound, records: records[item.build], oldPath: oldPath)
            {
                sources.set(index, found)
            }
        }
        let prepared = sources.all
        // A target without sources, or with one missing, is never planned, so it names no path for
        // the others. A seed whose checkout moved on since its last build has such targets.
        let driven = drivenTargets(
            needingJob: prepared.map { $0?.needsJob ?? false },
            paths: zip(prepared, oldNames).map { sources, names in
                sources == nil || sources?.missing != nil ? [] : names
            })
        let planned = Slots<Planned>(count: items.count)
        let plannedAt = Slots<Date>(count: items.count)
        // 2 and 3 for a target that emits its module, as soon as it is planned and on the thread that
        // planned it: its precompiled modules under their new names, then its module, while every
        // module it imports is still the one of the old build. Nothing that the other driver runs
        // read changes with that, and a module job takes longer than a driver run: emitting is over
        // when the longest one is, not that long after the last driver run.
        let renamer = Renamer(root: root, oldNames: oldNames.reduce(into: []) { $0.formUnion($1 ?? []) })
        let emitted = Slots<Emitted>(count: items.count)
        func runDrivers(for indices: [Int]) {
            ScanPool.concurrentPerform(iterations: indices.count, scheduling: scheduling) { position in
                guard !isCancelled() else { return }
                let index = indices[position]
                let item = items[index]
                guard let sources = prepared[index] else { return }
                let result = plan(
                    item.target, sources: sources, emits: item.emits, searchPaths: searchPaths[item.build],
                    scratch: scratch + "/\(index)")
                planned.set(index, result)
                plannedAt.set(index, Date())
                guard case .plan(let plan) = result, plan.emits, !isCancelled() else { return }
                if let module = patchedModule(plan, sources: sources, renamer: renamer) {
                    emitted.set(index, module)
                    return
                }
                guard plan.job != nil, plan.obstacle == nil else { return }
                let module = emitModule(
                    plan, renamer: renamer, records: records[item.build], root: root, oldPath: oldPath)
                emitted.set(index, module)
            }
        }
        // The targets whose module is emitted again come first, the largest module first: the
        // longest module jobs are among theirs, and the sooner they begin the sooner the step ends.
        let sizes = items.map { item -> Int in
            var info = stat()
            return lstat(item.target.modulePath, &info) == 0 ? Int(info.st_size) : 0
        }
        let order = items.indices.filter { driven[$0] }.sorted { left, right in
            let (leftEmits, rightEmits) = (prepared[left]?.needsJob == true, prepared[right]?.needsJob == true)
            if leftEmits != rightEmits { return leftEmits }
            return sizes[left] != sizes[right] ? sizes[left] > sizes[right] : left < right
        }
        let firstRoundStart = Date()
        runDrivers(for: order)
        // Module jobs went on after the last driver run of this round; the rest of planning follows them.
        let lastPlanned = max(firstRoundStart, plannedAt.all.compactMap { $0 }.max() ?? firstRoundStart)
        let firstRoundEnd = Date()
        let known = KnownPaths(planned.all.compactMap { $0?.paths })
        var undriven: [Int] = []
        for index in items.indices where !driven[index] && !isCancelled() {
            guard let sources = prepared[index] else { continue }
            if let oldMap = oldMaps[index],
                let derived = derivedPlan(
                    items[index].target, sources: sources, emits: items[index].emits, oldMap: oldMap, known: known,
                    scratch: scratch + "/\(index)")
            {
                if case .plan(let plan) = derived, plan.emits, sources.patch != nil {
                    if let module = patchedModule(plan, sources: sources, renamer: renamer) {
                        emitted.set(index, module)
                    } else if sources.obstacle == nil, sources.missing == nil {
                        // The module names one that its target's map does not have.
                        undriven.append(index)
                        continue
                    }
                }
                planned.set(index, derived)
                outcome.derivedMaps += 1
            } else if let missing = sources.missing {
                // As a driver run would have ended: sources that changed may not compile at all.
                let note = items[index].target.name + ": " + missing + " is missing"
                planned.set(index, sources.obstacle.map { .skipped($0, nil) } ?? .skipped("sources missing", note))
            } else {
                undriven.append(index)
            }
        }
        runDrivers(for: undriven)
        var collected: [(index: Int, build: Int, plan: Plan)] = []
        for (index, (item, result)) in zip(items, planned.all).enumerated() {
            if prepared[index] == nil { skip("no sources", item.target) }
            switch result {
            case .plan(let plan)?: collected.append((index, item.build, plan))
            case .unchanged?: outcome.unchanged += 1
            case .skipped(let reason, let note)?:
                skip(reason, item.target)
                if let note { outcome.notes.append(note) }
            case nil: break
            }
        }
        let plans = collected
        let planning = lastPlanned.timeIntervalSince(partStart) + Date().timeIntervalSince(firstRoundEnd)
        outcome.durations += [("planning", planning), ("emitting", Date().timeIntervalSince(partStart) - planning)]
        partStart = Date()
        guard !isCancelled() else { return outcome }

        // 2. The precompiled modules of the other targets under their new names, and the listing
        // told of all of them. Each stays one file, and its old name becomes a link to it: other
        // precompiled modules and the debug information of every object file go on using the old
        // name, and Clang refuses a module that it finds in two files.
        let listing = listing ?? TreeListing(root: root)
        let done = emitted.all
        for (index, _, plan) in plans where done[index] == nil {
            let status: Emitted
            if !renamer.rename(plan.renames) {
                status = .failed("precompiled module missing", nil)
            } else if let obstacle = plan.obstacle {
                status = .failed(obstacle, nil)
            } else {
                status = .notNeeded
            }
            emitted.set(index, status)
        }
        renamer.finish()
        outcome.renamedModules = renamer.count
        let removed = renamer.removed
        if !removed.isEmpty {
            outcome.notes.append(
                "compiled again by the next build, as what imports them may not match these modules: "
                    + removed.map { ($0 as NSString).lastPathComponent }.sorted().joined(separator: ", "))
        }
        listing.update(renamedFiles: renamer.moved, removed: removed, addedSymlinks: renamer.linked)

        // 4. Each module in place of the old one and of its copies, with the size llbuild remembers.
        // Where they go is known before the first is put there. Then the rules that hold the records
        // of those files are looked for at once, in one pass over each build's rules.
        let candidates = moduleFiles(in: listing)
        let results = emitted.all
        var destinations: [Int: Destination] = [:]
        var claims = Claims()
        for (index, _, plan) in plans {
            guard case .module(let module, _)? = results[index] else { continue }
            var destination = destination(of: module, for: plan, among: candidates)
            // A module whose files another one goes to is in place with it if it is the same.
            if case .files(let places) = destination, let isSame = claims.claim(places.map(\.path), for: module) {
                destination = .nowhere(isSame ? .unchanged : .refused("module shared"))
            }
            destinations[index] = destination
        }
        let holders = builds.indices.map { build in
            let places = plans.filter { $0.build == build }.flatMap { plan -> [Place] in
                guard case .files(let places)? = destinations[plan.index] else { return [] }
                return places
            }
            return RecordHolders(of: places.map(\.oldRecord), in: builds[build].rules, scheduling: scheduling)
        }
        for (index, build, plan) in plans {
            switch results[index] {
            case .module(let module, let isPatched)?:
                let placement: Placement
                switch destinations[index] ?? .nowhere(.refused("module missing")) {
                case .files(let places):
                    placement = place(module, at: places, holders: holders[build], rules: &builds[build].rules)
                case .nowhere(let outcome): placement = outcome
                }
                switch placement {
                case .placed(let changed):
                    builds[build].changedRules.formUnion(changed)
                    if isPatched {
                        outcome.patched += 1
                    } else {
                        outcome.refreshed += 1
                        if !plan.oldSources.isEmpty { outcome.fromOldSources += 1 }
                    }
                case .unchanged: outcome.unchanged += 1
                case .refused(let reason): skip(reason, plan.target)
                }
            case .notNeeded?: outcome.unimported += 1
            case .failed(let reason, let note)?:
                skip(reason, plan.target)
                if let note { outcome.notes.append(note) }
                // Without its precompiled modules the target keeps the map that names the old ones.
                if reason == "precompiled module missing" { continue }
            case nil: continue
            }
            // The driver writes this map on every run; with it the folder is as that run leaves it,
            // and a later move finds the names the precompiled modules have now.
            try? FileManager.default.removeItem(atPath: plan.oldMap)
            try? FileManager.default.copyItem(atPath: plan.newMap, toPath: plan.oldMap)
        }
        for build in builds {
            if let problem = build.save() { outcome.notes.append(problem) }
        }
        finish("placing")
        return outcome
    }
    // swiftlint:enable cyclomatic_complexity function_body_length
}

extension ModuleRelocator {
    /// What llbuild remembers of one build.
    private struct Build {
        let databasePath: String
        let database: BuildDatabase
        /// The times of the database file, which it keeps.
        let info: stat
        var rules: [(id: Int64, key: [UInt8], value: [UInt8])]
        let records: FileRecords
        var changedRules: Set<Int> = []
        /// Whether `swift build` made the records: it keeps them in `out`, Xcode in `Build`.
        let isSwiftBuild: Bool

        init?(folder: String) {
            databasePath = folder + "/build.db"
            let products = URL(fileURLWithPath: folder).deletingLastPathComponent().deletingLastPathComponent()
            isSwiftBuild = products.lastPathComponent == "out"
            var info = stat()
            guard lstat(databasePath, &info) == 0, let database = try? BuildDatabase(path: databasePath),
                let rules = try? database.values()
            else { return nil }
            self.database = database
            self.info = info
            self.rules = rules
            records = FileRecords(rules: rules)
        }

        /// Writes the rules that changed; returns what went wrong, if something did.
        func save() -> String? {
            guard !changedRules.isEmpty else { return nil }
            var problem: String?
            do {
                try database.setValues(changedRules.map { (rules[$0].id, rules[$0].value) })
            } catch {
                problem = "\(error)"
            }
            var times = [info.st_atimespec, info.st_mtimespec]
            utimensat(AT_FDCWD, databasePath, &times, 0)
            return problem
        }
    }
}

// MARK: - Which targets

extension ModuleRelocator {
    /// What the module of a target is good for after the move.
    private enum Use {
        /// Nothing: the target is never compiled again, so its module is never emitted again.
        case none
        /// Its precompiled modules: the target may be compiled again, but no target imports its module.
        case compiling
        /// Being imported: another target is compiled against the module.
        case imported
    }

    /// The step is about the first edit of a source file. It leaves out the targets nobody edits,
    /// and emits no module that nothing is compiled against.
    private static func uses(
        of targets: [Target], root: String, scheduling: RelocationPriority?
    ) -> [Use] {
        let facts = Slots<(imports: Set<String>, isEdited: Bool)>(count: targets.count)
        ScanPool.concurrentPerform(iterations: targets.count, scheduling: scheduling) { index in
            let target = targets[index]
            // The checkouts of dependencies are part of the build folder, and nobody edits them there.
            // What a build tool plugin generates is not theirs: a prebuild command runs before every
            // build, and one that writes its file each time has the target compiled each time.
            facts.set(
                index,
                (target.imports, target.sources.contains { !$0.hasPrefix(root + "/") || isPluginOutput($0) }))
        }
        let imports = facts.all.map { $0?.imports ?? [] }
        var isCompiled = facts.all.map { $0?.isEdited ?? true }

        // A target that imports a module of an edited target is compiled again when that one changes.
        var compiledNames = Set(targets.indices.filter { isCompiled[$0] }.map { targets[$0].name })
        var grew = true
        while grew {
            grew = false
            for index in targets.indices where !isCompiled[index] && !imports[index].isDisjoint(with: compiledNames) {
                isCompiled[index] = true
                compiledNames.insert(targets[index].name)
                grew = true
            }
        }

        // Modules go by name here: two targets with one module name both count as imported.
        var importers: [String: Int] = [:]
        for names in imports {
            for name in names { importers[name, default: 0] += 1 }
        }
        return targets.indices.map { index in
            guard isCompiled[index] else { return .none }
            let name = targets[index].name
            // A target with code in C lists its own module, the part that is not Swift.
            let others = (importers[name] ?? 0) - (imports[index].contains(name) ? 1 : 0)
            return others > 0 ? .imported : .compiling
        }
    }

    /// Whether a source file is one that a build tool plugin wrote: below `plugins/outputs` of a
    /// `swift build`, or Xcode's `BuildToolPluginIntermediates`.
    static func isPluginOutput(_ path: String) -> Bool {
        [PathMapping.swiftBuildPluginOutputs, PathMapping.pluginOutputParent].contains { path.contains("/" + $0 + "/") }
    }
}

// MARK: - Targets

extension ModuleRelocator {
    /// One Swift target's driver invocation, as Swift Build recorded it.
    private struct Target {
        let compiler: String
        let arguments: [String]
        let environment: [String: String]
        let workingDirectory: String
        /// Where the driver keeps the target's records, among them its explicit module map.
        let recordsDirectory: String
        let modulePath: String
        /// The module's name. Two targets may share it: a program and the variant its tests import.
        let name: String
        let scanDiagnosticsPath: String?

        init?(task: TaskStore.Task) {
            let all = task.arguments.map { String(decoding: $0, as: UTF8.self) }
            guard let separator = all.firstIndex(of: "--"), separator + 2 < all.count else { return nil }
            let arguments = Array(all[(separator + 2)...])
            func value(of option: String) -> String? {
                guard let index = arguments.lastIndex(of: option), index + 1 < arguments.count else { return nil }
                return arguments[index + 1]
            }
            // Without explicit modules, module names are the compiler's own business.
            guard arguments.contains("-explicit-module-build"), let modulePath = value(of: "-emit-module-path"),
                let outputFileMap = value(of: "-output-file-map"),
                let workingDirectory = value(of: "-working-directory")
            else { return nil }
            compiler = all[separator + 1]
            self.arguments = arguments
            environment = Dictionary(
                task.environment.map {
                    (String(decoding: $0.key, as: UTF8.self), String(decoding: $0.value, as: UTF8.self))
                }, uniquingKeysWith: { _, last in last })
            self.workingDirectory = workingDirectory
            recordsDirectory = (outputFileMap as NSString).deletingLastPathComponent
            self.modulePath = modulePath
            name =
                value(of: "-module-name")
                ?? ((modulePath as NSString).lastPathComponent as NSString).deletingPathExtension
            scanDiagnosticsPath = value(of: "-dependency-scan-serialize-diagnostics-path")
        }

        /// The explicit module maps the old build left for the target, the newest first. The driver
        /// numbers them, and a build that planned two targets with one module name counted on.
        var moduleMaps: [String] {
            let prefix = name + "-dependencies-"
            func modified(_ path: String) -> Date {
                (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date ?? .distantPast
            }
            return ((try? FileManager.default.contentsOfDirectory(atPath: recordsDirectory)) ?? [])
                .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }
                .map { recordsDirectory + "/" + $0 }
                .sorted { modified($0) > modified($1) }
        }

        /// The names of the modules the old build compiled the target against.
        var imports: Set<String> {
            var names: Set<String> = []
            for map in moduleMaps {
                guard let data = FileManager.default.contents(atPath: map) else { continue }
                for case let entry as [String: Any] in (try? JSONSerialization.jsonObject(with: data)) as? [Any] ?? [] {
                    if let name = entry["moduleName"] as? String { names.insert(name) }
                }
            }
            return names
        }

        /// The Swift files the target is compiled from: those in its file lists and those named outright.
        var sources: [String] {
            var result: [String] = []
            for argument in arguments {
                if argument.hasPrefix("@") {
                    let list = (try? String(contentsOfFile: String(argument.dropFirst()), encoding: .utf8)) ?? ""
                    result += list.split(separator: "\n").flatMap { shellWords($0).words }
                } else if argument.hasSuffix(".swift"), argument.hasPrefix("/") {
                    result.append(argument)
                }
            }
            return result
        }

        /// The arguments with some source files read from other places. A file list that names one
        /// of them is written anew into `directory`.
        func arguments(reading substitutes: [String: String], listsIn directory: String) -> [String]? {
            guard !substitutes.isEmpty else { return arguments }
            var result: [String] = []
            for (index, argument) in arguments.enumerated() {
                guard argument.hasPrefix("@"),
                    let list = try? String(contentsOfFile: String(argument.dropFirst()), encoding: .utf8)
                else {
                    result.append(substitutes[argument] ?? argument)
                    continue
                }
                var replaced = false
                let lines = list.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
                    let words = shellWords(line).words
                    guard words.count == 1, let substitute = substitutes[words[0]] else { return String(line) }
                    replaced = true
                    // One word to whatever reads the list: a backslash keeps the next character as it is.
                    return String(substitute.flatMap { " \t\\\"'".contains($0) ? ["\\", $0] : [$0] })
                }
                guard replaced else {
                    result.append(argument)
                    continue
                }
                let path = directory + "/\(index)-" + (argument as NSString).lastPathComponent
                do {
                    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                    try lines.joined(separator: "\n").write(toFile: path, atomically: false, encoding: .utf8)
                } catch {
                    return nil
                }
                result.append("@" + path)
            }
            return result
        }
    }

    /// The targets of every build description, each module once; a newer description wins.
    private static func targets(in buildData: String) -> [Target] {
        func modified(_ description: String) -> Date {
            let attributes = try? FileManager.default.attributesOfItem(atPath: description + "/task-store.msgpack")
            return attributes?[.modificationDate] as? Date ?? .distantPast
        }
        let descriptions = ((try? FileManager.default.contentsOfDirectory(atPath: buildData)) ?? [])
            .filter { $0.hasSuffix(".xcbuilddata") }
            .map { buildData + "/" + $0 }
            .sorted { modified($0) > modified($1) }
        var targets: [Target] = []
        var seen: Set<String> = []
        for description in descriptions {
            guard let store = try? TaskStore(contentsOf: description + "/task-store.msgpack") else { continue }
            for task in store.tasks where task.description.hasPrefix("SwiftDriver Compilation Requirements ") {
                guard let target = Target(task: task), seen.insert(target.modulePath).inserted else { continue }
                targets.append(target)
            }
        }
        return targets
    }
}

// MARK: - Planning

extension ModuleRelocator {
    /// Where the module job of a target reads its sources, and whether it is needed at all.
    private struct Sources {
        /// Sources read from where the old build had them, because they changed at the new place.
        let asBuilt: [String: String]
        /// Why the module of the old build cannot be emitted, if it cannot.
        let obstacle: String?
        /// The module of the old build, ready to get the new names; nil if only the compiler can give
        /// it these.
        let patch: ModulePatch?
        /// Whether the module is emitted again, which takes the job that the driver plans.
        let needsJob: Bool
        /// A source file that is not where the driver would read it, if one is not. The driver
        /// cannot plan the target then: it fails without naming a module path.
        let missing: String?

        /// Nil for a target without sources.
        init?(
            of target: Target, emits: Bool, patches: Bool, records: FileRecords, oldPath: (String) -> String
        ) {
            // The module has to be the one of the old build, or the targets that import it would not be
            // compiled against what they find. So it is emitted from the sources that build compiled: a
            // file that changed since is read where it was then, if it is still there as it was.
            let sources = target.sources
            guard !sources.isEmpty else { return nil }
            var asBuilt: [String: String] = [:]
            var obstacle: String?
            for source in sources where emits && !records.isUnchanged(source) {
                let old = oldPath(source)
                guard old != source, records.isUnchanged(source, at: old) else {
                    // The target is compiled again anyway, and for that its precompiled modules still
                    // get their names, from the sources as they are now.
                    obstacle = "sources changed"
                    asBuilt = [:]
                    break
                }
                asBuilt[source] = old
            }
            self.asBuilt = asBuilt
            self.obstacle = obstacle
            missing = ModuleRelocator.missingSource(of: sources, readingFrom: asBuilt)
            let module = emits && patches ? FileManager.default.contents(atPath: target.modulePath) : nil
            patch = module.flatMap { ModulePatch([UInt8]($0)) }
            needsJob = emits && patch == nil && obstacle == nil && missing == nil
        }
    }

    /// The first of `sources` that is not there, each looked for where the driver reads it:
    /// in `substitutes` if that has it, or where it is named.
    static func missingSource(of sources: [String], readingFrom substitutes: [String: String]) -> String? {
        sources.first { access(substitutes[$0] ?? $0, F_OK) != 0 }
    }

    /// The job that emits a target's module, with every output sent to a scratch directory.
    private struct Job {
        let arguments: [String]
        let environment: [String: String]
        /// Where the job writes the module.
        let output: String
        /// Where the job lists every file it read.
        let dependencies: String
    }

    /// What the driver would do for a target at the new place.
    private struct Plan {
        let target: Target
        /// The job that emits the module; none for a map that was derived without the driver.
        let job: Job?
        /// The explicit module map at the new place, and the one of the old build it replaces.
        let newMap: String
        let oldMap: String
        /// Precompiled modules the new map names differently, as old and new path.
        let renames: [(old: String, new: String)]
        /// Every module path of the old map that the new map has, with the path it has there.
        let paths: [(old: String, new: String)]
        /// Sources read from where the old build had them, because they changed at the new place.
        let oldSources: Set<String>
        /// Whether another target is compiled against the module, so that it has to be emitted.
        let emits: Bool
        /// Why the module of the old build cannot be emitted, if it cannot.
        let obstacle: String?
    }

    private enum Planned {
        case plan(Plan)
        /// The new map is the old one; these are its module paths, each with itself.
        case unchanged(paths: [(old: String, new: String)])
        case skipped(String, String?)

        /// What the driver run found about module paths.
        var paths: [(old: String, new: String)]? {
            switch self {
            case .plan(let plan): plan.paths
            case .unchanged(let paths): paths
            case .skipped: nil
            }
        }
    }

    private static func plan(
        _ target: Target, sources: Sources, emits: Bool, searchPaths: [String: String], scratch: String
    ) -> Planned {
        let temporary = scratch + "/tmp"
        let listing = scratch + "/jobs"
        guard (try? FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: true)) != nil,
            let driverArguments = target.arguments(reading: sources.asBuilt, listsIn: scratch + "/lists")
        else { return .skipped("no scratch space", nil) }
        var environment = target.environment
        environment["TMPDIR"] = temporary + "/"

        // The dependency scan writes its diagnostics, which llbuild tracks as an output of the build.
        let diagnostics = target.scanDiagnosticsPath.flatMap(Snapshot.init)
        // The driver scans in its own process, as the build's service does: with its search paths.
        let status = run(
            target.compiler, driverArguments + ["-driver-print-jobs"],
            environment: environment.merging(searchPaths) { _, launched in launched },
            directory: target.workingDirectory, output: listing, errors: scratch + "/errors")
        diagnostics?.restore()
        guard status == 0, let jobs = try? String(contentsOfFile: listing, encoding: .utf8) else {
            // Sources that changed may not compile at all, which is not for this step to report.
            if let obstacle = sources.obstacle { return .skipped(obstacle, nil) }
            // A driver that says nothing has still failed for a reason worth a line.
            let silent =
                status.map { "the driver ended with status \($0) and no message" }
                ?? "\(target.compiler) could not be run in \(target.workingDirectory)"
            return .skipped(
                "driver failed", firstLine(of: scratch + "/errors", for: target) ?? target.name + ": " + silent)
        }
        guard var job = moduleJob(in: jobs) else { return .skipped("no separate module job", nil) }
        guard let mapIndex = job.arguments.firstIndex(of: "-explicit-swift-module-map-file"),
            mapIndex + 1 < job.arguments.count
        else { return .skipped("module job without module map", nil) }
        // Outputs named in a file could not be sent elsewhere.
        guard !job.arguments.contains("-supplementary-output-file-map") else {
            return .skipped("module job with output file map", nil)
        }
        let newMap = job.arguments[mapIndex + 1]
        guard let newData = FileManager.default.contents(atPath: newMap), let oldMap = target.moduleMaps.first,
            let oldData = FileManager.default.contents(atPath: oldMap)
        else { return .skipped("no module map", nil) }
        let paths = pathPairs(from: oldData, to: newData)
        if newData == oldData { return .unchanged(paths: paths) }

        // Send every output to the scratch directory and drop what only the stand-alone driver adds.
        let outputs = scratch + "/out"
        try? FileManager.default.createDirectory(atPath: outputs, withIntermediateDirectories: true)
        var arguments: [String] = []
        var output: String?
        var dependencies: String?
        var index = 1
        while index < job.arguments.count {
            let argument = job.arguments[index]
            index += 1
            guard index < job.arguments.count else {
                arguments.append(argument)
                break
            }
            if argument == "-new-driver-path" {
                index += 1
            } else if argument == "-o" || argument == "-serialize-diagnostics-path"
                || (argument.hasPrefix("-emit-") && argument.hasSuffix("-path"))
            {
                let redirected = outputs + "/\(index)-" + (job.arguments[index] as NSString).lastPathComponent
                if argument == "-o" {
                    guard job.arguments[index] == target.modulePath else {
                        return .skipped("module job for another module", job.arguments[index])
                    }
                    output = redirected
                } else if argument == "-emit-dependencies-path" {
                    dependencies = redirected
                }
                arguments += [argument, redirected]
                index += 1
            } else {
                arguments.append(argument)
            }
        }
        guard let output else { return .skipped("module job without output", nil) }
        if dependencies == nil {
            arguments += ["-emit-dependencies-path", outputs + "/dependencies.d"]
        }
        job.environment.merge(environment) { own, _ in own }
        return .plan(
            Plan(
                target: target,
                job: Job(
                    arguments: [job.arguments[0]] + arguments, environment: job.environment, output: output,
                    dependencies: dependencies ?? outputs + "/dependencies.d"),
                newMap: newMap, oldMap: oldMap, renames: paths.filter { $0.old != $0.new }, paths: paths,
                oldSources: Set(sources.asBuilt.values), emits: emits, obstacle: sources.obstacle))
    }

    /// The plan for a target whose module the compiler does not emit, from what driver runs for other targets
    /// found, or nil if they did not find every module path of its map.
    private static func derivedPlan(
        _ target: Target, sources: Sources, emits: Bool, oldMap: OldMap, known: KnownPaths,
        scratch: String
    ) -> Planned? {
        guard let (map, renames) = derivedMap(from: oldMap.data, known: known) else { return nil }
        guard !renames.isEmpty else { return .unchanged(paths: []) }
        let newMap = scratch + "/" + (oldMap.path as NSString).lastPathComponent
        guard (try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)) != nil,
            (try? map.write(to: URL(fileURLWithPath: newMap))) != nil
        else { return nil }
        return .plan(
            Plan(
                target: target, job: nil, newMap: newMap, oldMap: oldMap.path, renames: renames,
                paths: oldMap.paths.values.compactMap { path in known[path].map { (path, $0) } },
                oldSources: [], emits: emits, obstacle: sources.obstacle))
    }
}

// MARK: - Emitting

extension ModuleRelocator {
    private enum Emitted {
        /// The module, and whether the new names were written into the old one.
        case module([UInt8], isPatched: Bool)
        /// No target imports the module.
        case notNeeded
        case failed(String, String?)
    }

    /// Gives the precompiled modules a plan names their new names, and the plan's module the same
    /// names in it. That is the module of the old build whatever became of its sources since. Nil if
    /// that takes the compiler.
    private static func patchedModule(_ plan: Plan, sources: Sources, renamer: Renamer) -> Emitted? {
        guard let module = sources.patch?.module(naming: plan.paths) else { return nil }
        guard renamer.rename(plan.renames) else { return .failed("precompiled module missing", nil) }
        return .module(module, isPatched: true)
    }

    /// Gives the precompiled modules a plan names their new names, then emits the plan's module.
    private static func emitModule(
        _ plan: Plan, renamer: Renamer, records: FileRecords, root: String, oldPath: (String) -> String
    ) -> Emitted {
        guard renamer.rename(plan.renames) else { return .failed("precompiled module missing", nil) }
        guard let job = plan.job else { return .notNeeded }
        let result = emit(job, of: plan.target, renamer: renamer)
        if case .module = result,
            let input = changedInput(
                of: job, oldSources: plan.oldSources, records: records, root: root, oldPath: oldPath)
        {
            return .failed("inputs changed", plan.target.name + ": " + input + " is not as it was built")
        }
        return result
    }

    private static func emit(_ job: Job, of target: Target, renamer: Renamer) -> Emitted {
        let errors = job.output + ".errors"
        let status = run(
            job.arguments[0], Array(job.arguments.dropFirst()), environment: job.environment,
            directory: target.workingDirectory, output: job.output + ".output", errors: errors)
        guard status == 0, let module = FileManager.default.contents(atPath: job.output), !module.isEmpty else {
            renamer.refuse(refusedModules(in: (try? String(contentsOfFile: errors, encoding: .utf8)) ?? ""))
            return .failed("module job failed", firstLine(of: errors, for: target))
        }
        return .module([UInt8](module), isPatched: false)
    }

    /// A file the module job read that is not as the old build saw it, if there is one. Then the
    /// module is not the old build's either: a changed header changes what a module says.
    private static func changedInput(
        of job: Job, oldSources: Set<String>, records: FileRecords, root: String, oldPath: (String) -> String
    ) -> String? {
        guard let listing = try? String(contentsOfFile: job.dependencies, encoding: .utf8) else {
            return job.dependencies
        }
        var checked: Set<String> = []
        for line in listing.split(separator: "\n") {
            // "output : input input …", the way make reads it.
            let words = shellWords(line).words
            guard let colon = words.firstIndex(of: ":") else { continue }
            for input in words[(colon + 1)...] where checked.insert(input).inserted {
                // The build folder is the old build's, and so is a source taken from the old worktree.
                if input.hasPrefix(root + "/") || oldSources.contains(input) { continue }
                if records.knows(input) ? !records.isUnchanged(input) : oldPath(input) != input { return input }
            }
        }
        return nil
    }

    /// Makes `directory` and the directories above it that are missing, if it moved with the
    /// checkout or the build folder and was there before the move. Returns the ones it made, the
    /// outermost first.
    private static func makeMissingDirectories(to directory: String, oldPath: (String) -> String) -> [String] {
        var isDirectory: ObjCBool = false
        let old = oldPath(directory)
        guard !FileManager.default.fileExists(atPath: directory), old != directory,
            FileManager.default.fileExists(atPath: old, isDirectory: &isDirectory), isDirectory.boolValue
        else { return [] }
        var missing: [String] = []
        var ancestor = directory
        while ancestor.count > 1, !FileManager.default.fileExists(atPath: ancestor) {
            missing.append(ancestor)
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        return missing.reversed().filter { mkdir($0, 0o755) == 0 }
    }

    private static func firstLine(of path: String, for target: Target) -> String? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n")
        guard let line = lines.first(where: { $0.contains("error") }) ?? lines.first else { return nil }
        return target.name + ": " + line.prefix(300)
    }
}

// MARK: - Files and their records

extension ModuleRelocator {
    /// The stored values of llbuild's rules, asked about single files.
    private struct FileRecords {
        /// The size and time llbuild stored for a file it knows as a node, by path.
        private var nodes: [String: [UInt8]] = [:]

        init(rules: [(id: Int64, key: [UInt8], value: [UInt8])]) {
            // A node's value: kind, number of files, then for each device, inode, mode, size, time and checksum.
            let header = 5, recordOffset = header + 24, kindOfFile: UInt8 = 2
            for rule in rules where rule.key.first == UInt8(ascii: "N") && rule.value.count >= recordOffset + 24 {
                guard rule.value[0] == kindOfFile, Array(rule.value[1..<header]) == [1, 0, 0, 0] else { continue }
                nodes[String(decoding: rule.key.dropFirst(), as: UTF8.self)] =
                    Array(rule.value[recordOffset..<recordOffset + 24])
            }
        }

        /// Whether llbuild has seen the file.
        func knows(_ path: String) -> Bool { nodes[path] != nil }

        /// Whether a file is as llbuild saw it when the folder was last built.
        func isUnchanged(_ path: String) -> Bool { isUnchanged(path, at: path) }

        /// Whether the file at `location` is what llbuild saw at `path` when the folder was last built.
        func isUnchanged(_ path: String, at location: String) -> Bool {
            var info = stat()
            guard stat(location, &info) == 0, let stored = nodes[path] else { return false }
            return stored == ModuleRelocator.record(size: Int(info.st_size), time: info.st_mtimespec)
        }
    }

    /// A file that receives the new module.
    private struct Place {
        let path: String
        let oldRecord: [UInt8]
        let newRecord: [UInt8]

        init?(path: String, newSize: Int) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            self.path = path
            oldRecord = ModuleRelocator.record(size: Int(info.st_size), time: info.st_mtimespec)
            newRecord = ModuleRelocator.record(size: newSize, time: info.st_mtimespec)
        }
    }

    private enum Placement {
        /// The module is in place; these rules of the build database changed with it.
        case placed(Set<Int>)
        case unchanged
        case refused(String)
    }

    /// Where an emitted module goes.
    private enum Destination {
        /// In place of these files.
        case files([Place])
        /// Nowhere, for this reason.
        case nowhere(Placement)
    }

    /// The files that receive an emitted module: the old one and its copies.
    private static func destination(
        of module: [UInt8], for plan: Plan, among candidates: [Int: [String]]
    ) -> Destination {
        guard let old = FileManager.default.contents(atPath: plan.target.modulePath).map({ [UInt8]($0) }) else {
            return .nowhere(.refused("module missing"))
        }
        if old == module { return .nowhere(.unchanged) }
        // Whatever is byte for byte the old module is a copy of it, wherever the build put it.
        let copies = (candidates[old.count] ?? []).filter { path in
            path != plan.target.modulePath
                && FileManager.default.contents(atPath: path).map { [UInt8]($0) == old } == true
        }
        let places = ([plan.target.modulePath] + copies).compactMap { Place(path: $0, newSize: module.count) }
        guard places.count == copies.count + 1 else { return .nowhere(.refused("module not on record")) }
        return .files(places)
    }

    /// Puts an emitted module in place of `places`, and gives llbuild's records of those files the
    /// new size in the rules `holders` found them in.
    private static func place(
        _ module: [UInt8], at places: [Place], holders: RecordHolders,
        rules: inout [(id: Int64, key: [UInt8], value: [UInt8])]
    ) -> Placement {
        // llbuild runs a task again when an output is not as it left it. A module whose record
        // cannot be corrected is better left alone: it costs a rebuild only once it is edited.
        guard places.allSatisfy({ holders.canCorrect($0.oldRecord) }) else { return .refused("module not on record") }
        guard places.allSatisfy({ overwrite($0.path, with: module) }) else { return .refused("module not writable") }
        var changed: Set<Int> = []
        for place in places where place.oldRecord != place.newRecord {
            for index in holders.rules(holding: place.oldRecord)
            where rules[index].value.replaceOccurrences(of: place.oldRecord, with: place.newRecord) > 0 {
                changed.insert(index)
            }
        }
        return .placed(changed)
    }

    /// A file as it was, to put it back after a tool rewrote it.
    private struct Snapshot {
        let path: String
        let contents: Data
        let times: [timespec]

        init?(path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, let contents = FileManager.default.contents(atPath: path) else {
                return nil
            }
            self.path = path
            self.contents = contents
            times = [info.st_atimespec, info.st_mtimespec]
        }

        func restore() {
            if FileManager.default.contents(atPath: path) != contents {
                try? contents.write(to: URL(fileURLWithPath: path))
            }
            var times = times
            utimensat(AT_FDCWD, path, &times, 0)
        }
    }
}
