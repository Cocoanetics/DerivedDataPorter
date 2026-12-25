import Foundation

/// Fixes the parts of an index store that byte patching cannot: unit file names and the derived database.
enum IndexStoreRelocator {
    struct Outcome {
        var renamedUnits = 0
        /// Names that units of modules keep or get besides the one of their path.
        var linkedUnits = 0
        /// Units that mention a moved path but whose name could not be re-derived.
        var unexplainedUnits = 0
        var removedDatabases = 0
        var removedCachedModules = 0
        /// Cached Swift modules that name no moved path and stay as they are.
        var keptCachedModules = 0
    }

    /// The name clang and swiftc give the unit for an output path: file name, dash, XXH3 of the path in base 36.
    static func unitName(forOutputPath path: String) -> String {
        (path as NSString).lastPathComponent + "-" + String(XXH3.hash(path), radix: 36, uppercase: true)
    }

    /// Removes the caches that cannot be patched and are rebuilt on demand. Run this before the
    /// files are patched, so that no time is spent on what is thrown away. What is removed is
    /// taken out of `listing`, which lists `root` otherwise.
    static func dropCaches(
        root: String, mapping: PathMapping, listing: TreeListing? = nil, scheduling: RelocationPriority? = nil
    ) -> Outcome {
        var outcome = Outcome()
        let listing = listing ?? TreeListing(root: root)
        // IndexStoreDB keys its LMDB tables by hashes of paths. It is a cache over the store and is
        // rebuilt from the unit files on first open, so the patched copy is dropped.
        var seen: Set<String> = []
        // Only trees that are gone leave the listing: what survives a failed removal is still
        // patched and checked for leftovers.
        var removed: [String] = []
        for file in listing.files where file.hasSuffix("/data.mdb") {
            var directory = (file as NSString).deletingLastPathComponent
            while directory.count > root.count,
                (directory as NSString).lastPathComponent.wholeMatch(of: /v\d+/) == nil
            {
                directory = (directory as NSString).deletingLastPathComponent
            }
            guard directory.count > root.count, seen.insert(directory).inserted else { continue }
            guard (try? FileManager.default.removeItem(atPath: directory)) != nil else { continue }
            outcome.removedDatabases += 1
            removed.append(directory)
        }
        listing.update(removedTrees: removed.sorted())

        // An implicit module cache holds what compilers built on demand, and they build it again.
        // A precompiled Clang module in it names the cache and the working directory it was built
        // for, in packed form (see `PackedStrings`): kept in another place, even with nothing a
        // byte search finds in it, it makes sourcekitd fail with "Loading the standard library
        // failed". All of them are removed. A Swift module in a cache was compiled from an
        // interface and keeps its paths as plain bytes: one that names a moved path is removed,
        // any other stays as it is. The standard library is such a module where the toolchain has
        // no prebuilt one that fits, and it takes longer to build than everything else in a cache.
        let caches: Set<Substring> = ["ModuleCache", "ModuleCache.noindex"]
        let cached = listing.files.filter { file in
            (file.hasSuffix(".pcm") || file.hasSuffix(".swiftmodule"))
                && !caches.isDisjoint(with: file.dropFirst(root.count).split(separator: "/"))
        }
        let unaffected = Slots<Bool>(count: cached.count)
        ScanPool.perform(iterations: cached.count, scheduling: scheduling) { index in
            guard cached[index].hasSuffix(".swiftmodule") else { return }
            let found = try? FilePatcher.matches(of: mapping.patterns, hashes: mapping.hashes, inFileAt: cached[index])
            if found?.isEmpty == true { unaffected.set(index, true) }
        }
        var emptied: Set<String> = []
        var gone: Set<String> = []
        for (file, isUnaffected) in zip(cached, unaffected.all) {
            if isUnaffected == true {
                outcome.keptCachedModules += 1
                continue
            }
            guard (try? FileManager.default.removeItem(atPath: file)) != nil else { continue }
            // Clang notes beside a module when it last checked it.
            try? FileManager.default.removeItem(atPath: file + ".timestamp")
            gone.formUnion([file, file + ".timestamp"])
            outcome.removedCachedModules += 1
            let folder = (file as NSString).deletingLastPathComponent
            if !caches.contains(Substring((folder as NSString).lastPathComponent)) { emptied.insert(folder) }
        }
        // A cache keeps its modules in folders named after a hash of the compiler's options. Where
        // those hold a moved path, no compiler looks into the folder again; elsewhere the compiler
        // makes it anew. An emptied one is removed either way.
        for folder in emptied where rmdir(folder) == 0 { gone.insert(folder) }
        listing.update(removed: gone)
        return outcome
    }

    /// Gives the unit files the names of their new paths. `root` is an already patched tree in
    /// which precompiled modules have their new names, `outcome` what `dropCaches` reported. The
    /// units it renames or links are noted in `listing`, which lists `root` otherwise.
    /// `isCancelled` is asked before every 128 units of a folder; once it is true, the units not yet
    /// begun keep their names.
    static func relocate(
        root: String, mapping: PathMapping, outcome: Outcome = Outcome(), listing: TreeListing? = nil,
        scheduling: RelocationPriority? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> Outcome {
        var outcome = outcome
        let listing = listing ?? TreeListing(root: root)
        // Each renamed unit under the name it was listed with, and that name by the unit's new one.
        var moved: [String: String] = [:]
        var listed: [String: String] = [:]
        var linked: [String] = []

        // A unit is named after a hash of its output path. Xcode passes a path relative to the build
        // directory, so its units keep their names; sourcekit-lsp passes an absolute one.
        let stores = listing.directories.filter { ($0 as NSString).lastPathComponent == "units" }
        let units: [(directory: String, name: String)] = stores.flatMap { directory in
            ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).map { (directory, $0) }
        }
        // Reading the units and hashing their paths is what takes the time, and it changes nothing:
        // it is done for all of them at once, and the renames one after the other.
        let found = Slots<Found>(count: units.count)
        ScanPool.perform(iterations: units.count, scheduling: scheduling) { index in
            guard !isCancelled() else { return }
            found.set(index, output(of: units[index].name, in: units[index].directory, mapping: mapping))
        }
        // The names given to units so far. What was read of a unit that had one before is gone.
        var given: Set<String> = []
        for (position, (unit, result)) in zip(units, found.all).enumerated() {
            // The units renamed before a stop are still noted in the listing.
            if position % 128 == 0, isCancelled() { break }
            let (directory, name) = unit
            let path = directory + "/" + name
            guard let result, !given.contains(path) else { continue }
            guard case .output(let candidate) = result else {
                if case .unexplained = result { outcome.unexplainedUnits += 1 }
                continue
            }
            // The folder of a precompiled header can have a number that the unit could not take:
            // the unit is named after the path the folder has now.
            let newPath = directory + "/" + unitName(forOutputPath: mapping.replacing(in: candidate))
            if newPath != path {
                // The units that depend on a module name its unit, and they are not written again:
                // the unit of a module is found under its old name as well.
                let isModule = !name[..<(name.lastIndex(of: "-") ?? name.endIndex)].hasSuffix(".o")
                guard isModule ? addName(newPath, to: path) : rename(path, newPath) == 0 else { continue }
                given.insert(newPath)
                outcome.renamedUnits += 1
                if isModule {
                    outcome.linkedUnits += 1
                    linked.append(newPath)
                } else {
                    let origin = listed.removeValue(forKey: path) ?? path
                    moved[origin] = newPath
                    listed[newPath] = origin
                }
            }
            // The module step leaves the old name of a precompiled module as a link to the new one.
            // A compiler asks for the unit of the path it was given, the new one.
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
                let folder = (candidate as NSString).deletingLastPathComponent
                let renamed = target.hasPrefix("/") ? target : folder + "/" + target
                let linkPath = directory + "/" + unitName(forOutputPath: renamed)
                // The unit written for that very path, if there is one, is of a later compile.
                if !given.contains(linkPath), addName(linkPath, to: newPath) {
                    given.insert(linkPath)
                    outcome.linkedUnits += 1
                    linked.append(linkPath)
                }
            }
        }
        listing.update(renamedFiles: moved, addedFiles: linked)
        return outcome
    }

    /// Gives a unit one more name. In a folder that was at this place before, an older unit can have
    /// it already.
    private static func addName(_ name: String, to unit: String) -> Bool {
        if link(unit, name) == 0 { return true }
        let spare = name + ".ddporter"
        guard errno == EEXIST, link(unit, spare) == 0 else { return false }
        // Renaming does nothing if both are names of one file.
        defer { unlink(spare) }
        return rename(spare, name) == 0
    }

    /// What a unit file says about its name.
    private enum Found {
        /// The output path, as the unit has it now, whose hash the unit was named after before the move.
        case output(String)
        /// The unit mentions a moved path, but none of its paths explains its name.
        case unexplained
        case nothing
    }

    private static func output(of name: String, in directory: String, mapping: PathMapping) -> Found {
        guard let dash = name.lastIndex(of: "-") else { return .nothing }
        let base = String(name[..<dash])
        guard let data = FileManager.default.contents(atPath: directory + "/" + name) else { return .nothing }
        // The name before the move: a hash of the source path in it has been replaced by now.
        let oldName = mapping.reversing(in: name)
        for candidate in outputPathCandidates(in: data, endingWith: base)
        where unitName(forOutputPath: mapping.reversing(in: candidate)) == oldName {
            return .output(candidate)
        }
        return mapping.pairs.contains(where: { data.range(of: Data($0.new.utf8)) != nil }) ? .unexplained : .nothing
    }

    /// Path-like strings in a unit file that end with the given file name. The unit stores its paths
    /// back to back, so every "/" inside the printable run before the name starts a candidate.
    private static func outputPathCandidates(in data: Data, endingWith base: String) -> [String] {
        let bytes = [UInt8](data)
        let needle = Array(base.utf8)
        var candidates: [String] = []
        var searchStart = 0
        while let range = data.range(of: Data(needle), in: searchStart..<bytes.count) {
            searchStart = range.lowerBound + 1
            var runStart = range.lowerBound
            while runStart > 0, bytes[runStart - 1] >= 0x20, bytes[runStart - 1] < 0x7F { runStart -= 1 }
            for index in runStart..<range.lowerBound where bytes[index] == UInt8(ascii: "/") {
                candidates.append(String(decoding: bytes[index..<range.upperBound], as: UTF8.self))
            }
        }
        return candidates
    }
}
