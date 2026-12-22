import Foundation

/// The file-system steps of a relocation: clone, patch, timestamps.
enum Relocator {
    /// Clones a directory tree. On APFS this is one copy-on-write call that keeps every timestamp.
    static func clone(from source: String, to destination: String) throws {
        if clonefile(source, destination, 0) == 0 { return }
        // Different volume or no clone support: fall back to a full copy that keeps metadata.
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE)
        guard copyfile(source, destination, nil, flags) == 0 else {
            throw PorterError("Cannot copy \(source) to \(destination): \(String(cString: strerror(errno)))")
        }
    }

    /// The hashes of moved paths in the names of files the builds below `folders` wrote. Each
    /// folder holds an `XCBuildData` directory that is not patched yet.
    static func pathHashes(in folders: [String], mapping: PathMapping, readOnly: Bool = false) -> PathHashes {
        var nodes: [[UInt8]] = []
        for folder in folders {
            let path = folder + "/XCBuildData/build.db"
            guard FileManager.default.fileExists(atPath: path),
                let database = try? BuildDatabase(path: path, readOnly: readOnly)
            else {
                continue
            }
            nodes += (try? database.nodePaths()) ?? []
        }
        return PathHashes(nodes: nodes, newPath: mapping.replacing(in:))
    }

    /// What `patchTree` leaves for the final check.
    struct PatchedTree {
        /// The files in which there was nothing to replace, each with its state at that time.
        var untouched: [String: FileStamp] = [:]
        /// The files patched at the places a seed index recorded, or found by scanning them in full,
        /// each with its state after that. Only with a check that `patchTree` was given.
        var recorded: [String: RecordedPatch] = [:]
        /// How many bytes from a recorded place on a replacement can reach.
        var reach = 0
    }

    struct RecordedPatch {
        let stamp: FileStamp
        var entry: ScanIndex.Entry
        /// Whether `entry` is what the scan that patched the file passed, not a seed index's record.
        /// It records no packed paths.
        var isScanned = false
        /// Whether the final check's search found nothing right after patching, while the file
        /// was at hand: then that check need not read it again unless it changed since.
        var isChecked = false
    }

    /// What the final check looks for in a file patched at the places a seed index recorded, for
    /// `patchTree` to look right after patching it. See `leftovers` for when it may be passed.
    struct RecordedCheck {
        let patterns: [BytePattern]
        let packed: [PackedStrings.Pattern]
        let packedHitsHold: Bool

        /// Whether a pattern occurs around the places `patch` recorded in `file`, and around the
        /// replacements written there, which reach `reach` bytes.
        func finds(in file: String, patch: RecordedPatch, reach: Int) -> Bool {
            let hits = packedHitsHold && !patch.isScanned ? patch.entry.packedHits : nil
            let found = try? withMappedFile(at: file) { bytes in
                FilePatcher.contains(patterns, near: patch.entry.candidates, reach: reach, in: bytes)
                    || PackedStrings.mayOccur(in: file)
                        && !PackedStrings.matches(of: packed, in: bytes, hits: hits).isEmpty
            }
            return found == true
        }
    }

    /// Replaces the old paths in every file and symlink below `root`, and the hashes of old paths
    /// in the names of its files.
    ///
    /// Returns the files in which there was nothing to replace, each with its state at that time,
    /// so that the final check need not read them again, and those patched at the places `index`
    /// recorded, so that it need look only there.
    ///
    /// With `index`, written for `sourceRoot` of which `root` is a clone, a file that is as it was
    /// indexed is opened only if the index found something in it, and only the recorded places in
    /// it are looked at. The others are scanned in full. An index already `validated(against:)`
    /// `sourceRoot` after the clone was taken is not checked against it again.
    ///
    /// `renewingSignedCode` is for a folder that is not a fresh clone: its programs and libraries
    /// may have been run, and then they are replaced by patched clones instead of written to.
    /// Files it renames are noted in `listing`, which lists `root` otherwise.
    ///
    /// With `check`, each file patched at recorded places is looked at for what the final check
    /// looks for right away, while its pages are still at hand, and so is each file scanned in
    /// full: around the places where the scan passed a beginning of the patterns. That needs each
    /// of the check's patterns to begin with one of the patterns, or with one the index recorded,
    /// so that it can occur nowhere else; a file for which that does not hold is left to the
    /// final check.
    ///
    /// Once `monitor` is cancelled, the files not yet begun are left as they are.
    @discardableResult
    static func patchTree(
        at root: String, mapping: PathMapping, tally: Tally, renewingSignedCode: Bool = false,
        index: ScanIndex? = nil, sourceRoot: String? = nil, listing: TreeListing? = nil,
        check: RecordedCheck? = nil, monitor: Monitor = .none
    ) -> PatchedTree {
        let listing = listing ?? TreeListing(root: root)
        let files = listing.files
        let listedStamps = listing.stamps
        let hashes = mapping.hashes
        let patterns = mapping.bytePatterns
        let packed = PackedStrings.patterns(for: mapping.pairs.filter { $0.old != $0.new })
        let scanIndex = index.flatMap { index in
            sourceRoot.flatMap { index.supports(patterns + hashes.patterns) ? index.validated(against: $0) : nil }
        }
        let reach = (patterns.map(\.new.count) + hashes.patterns.map(\.new.count)).max() ?? 0
        let job = FileJob(
            patterns: patterns, hashes: hashes, packed: packed,
            packedHitsHold: scanIndex?.supports(packed: packed) == true, renewingSignedCode: renewingSignedCode,
            check: check, checksIndexed: check.map { scanIndex?.covers($0.patterns) == true } ?? false,
            checksScanned: check.map { checked in
                checked.patterns.allSatisfy { pattern in patterns.contains { pattern.old.starts(with: $0.old) } }
            } ?? false,
            reach: reach, tally: tally)
        let stamps = Slots<FileStamp>(count: files.count)
        let recorded = Slots<RecordedPatch>(count: files.count)
        let counter = Monitor.Counter("files", total: files.count, monitor: monitor)
        let renames = Slots<String>(count: files.count)
        ScanPool.perform(iterations: files.count, scheduling: monitor.scheduling) { index in
            guard counter.begin() else { return }
            defer { counter.advance() }
            do {
                var file = files[index]
                if let renamed = renamingHashes(of: file, hashes: hashes) {
                    file = renamed
                    renames.set(index, renamed)
                    tally.add("renamedFiles")
                }
                // A database's sidecar files are folded into it when it is patched, never patched as bytes.
                if let sidecar = ["-wal", "-shm", "-journal"].first(where: file.hasSuffix),
                    SQLitePatcher.isDatabase(String(file.dropLast(sidecar.count)))
                {
                    return
                }
                // The walk that listed the file learnt its state; a renamed one has another now.
                let known = scanIndex?.entry(
                    for: files[index], clonedAs: file, root: root,
                    cloned: file == files[index] ? listedStamps[index] : nil)
                switch try job.patch(file, known: known) {
                case .untouched(let stamp): if file == files[index] { stamps.set(index, stamp) }
                case .recorded(let patch): recorded.set(index, patch)
                case .done: break
                }
            } catch {
                tally.note("\(error)")
            }
        }
        for link in listing.symlinks where !monitor.isCancelled() {
            let isPatched = (try? FilePatcher.patch(symlinkAt: link, mapping: mapping)) == true
            if isPatched { tally.add("patchedSymlinks") }
        }
        tally.add("scannedFiles", files.count)
        let renameList = renames.all
        var renamed: [String: String] = [:]
        for (file, name) in zip(files, renameList) {
            if let name { renamed[file] = name }
        }
        if !renamed.isEmpty { listing.update(renamedFiles: renamed) }
        var result = PatchedTree()
        result.untouched.reserveCapacity(files.count)
        for (file, stamp) in zip(files, stamps.all) {
            if let stamp { result.untouched[file] = stamp }
        }
        // Under the name the file has now, which is the one the listing has.
        for ((file, patch), name) in zip(zip(files, recorded.all), renameList) {
            if let patch { result.recorded[name ?? file] = patch }
        }
        result.reach = reach
        return result
    }

    /// How one file is patched, for `patchTree`.
    private struct FileJob {
        enum Outcome {
            /// Nothing to replace, with the file's state then.
            case untouched(FileStamp)
            /// Patched at the places a seed index recorded, or scanned in full and patched, with
            /// the places the scan passed; the final check looks only there.
            case recorded(RecordedPatch)
            case done
        }

        let patterns: [BytePattern]
        let hashes: PathHashes
        let packed: [PackedStrings.Pattern]
        /// Whether the seed index recorded what `packed` are searched by.
        let packedHitsHold: Bool
        let renewingSignedCode: Bool
        let check: RecordedCheck?
        /// Whether `check` may look only at the places a seed index recorded.
        let checksIndexed: Bool
        /// Whether `check` may look only at the places a full scan passed.
        let checksScanned: Bool
        let reach: Int
        let tally: Tally

        /// `known` is the seed index's record of the file, and the file's state, if it is as indexed.
        func patch(_ file: String, known: (ScanIndex.Entry, FileStamp)?) throws -> Outcome {
            let entry = known?.0
            let kind = entry?.kind ?? Kind(of: file)
            // A profile finds the counters of a function by a hash of its name, and a name can
            // hold a path: with another path in it the counters are lost.
            if kind == .profile {
                tally.add("profiles")
                return .done
            }
            if let (entry, stamp) = known, entry.holdsNothing(at: file, packedHitsHold: packedHitsHold) {
                tally.add("indexedFiles")
                return .untouched(stamp)
            }
            let isDatabase = kind == .database
            if !isDatabase, entry != nil { tally.add("recordedFiles") }
            var scanned: (candidates: [Int], hasCoverageData: Bool)?
            var replaced =
                isDatabase
                ? try SQLitePatcher.patch(databaseAt: file, patterns: patterns, hashes: hashes)
                : try FilePatcher.patch(
                    fileAt: file, patterns: patterns, hashes: hashes, tally: tally,
                    renewingSignedCode: renewingSignedCode, recorded: entry,
                    scanned: entry == nil && checksScanned ? { scanned = ($0, $1) } : nil)
            if !isDatabase, PackedStrings.mayOccur(in: file) {
                let hits = packedHitsHold ? entry?.packedHits : nil
                let repacked = try PackedStrings.patch(fileAt: file, patterns: packed, hits: hits)
                tally.add("packedReplacements", repacked)
                replaced += repacked
            }
            if isDatabase { tally.add("databases") }
            if replaced > 0 {
                tally.add("patchedFiles")
                tally.add("replacements", replaced)
            }
            guard !isDatabase else { return .done }
            guard replaced > 0 else { return FileStamp(path: file).map { .untouched($0) } ?? .done }
            // Coverage data is written again elsewhere in the file than at the recorded places.
            let isTargeted =
                entry.map { checksIndexed && !$0.hasCoverageData } ?? scanned.map { !$0.hasCoverageData } ?? false
            guard let check, isTargeted, let stamp = FileStamp(path: file) else { return .done }
            let recorded = entry ?? ScanIndex.Entry(stamp: stamp, candidates: scanned?.candidates ?? [])
            // Stamped before the look: a change after the stamp makes the final check read the file again.
            var patch = RecordedPatch(stamp: stamp, entry: recorded, isScanned: entry == nil)
            patch.isChecked = !check.finds(in: file, patch: patch, reach: reach)
            if entry == nil, patch.isChecked {
                // The final check does not look at the file again; tens of thousands of lists of places
                // need not stay in memory until then.
                patch.entry.candidates = []
                tally.add("checkedScannedFiles")
            }
            return .recorded(patch)
        }
    }

    /// Gives a file the name with the new path hashes in it; returns that path if it did.
    private static func renamingHashes(of file: String, hashes: PathHashes) -> String? {
        let name = (file as NSString).lastPathComponent
        let newName = hashes.replacing(inName: name)
        guard newName != name else { return nil }
        let renamed = (file as NSString).deletingLastPathComponent + "/" + newName
        return rename(file, renamed) == 0 ? renamed : nil
    }

    /// What a file is, as far as its first bytes tell and the way it is patched depends on it.
    enum Kind: UInt8, Sendable {
        case other, database, profile

        init(of file: String) {
            self = .other
            let descriptor = open(file, O_RDONLY)
            guard descriptor >= 0 else { return }
            defer { close(descriptor) }
            var start = [UInt8](repeating: 0, count: SQLitePatcher.magic.count)
            let count = pread(descriptor, &start, start.count, 0)
            if count == start.count, start == SQLitePatcher.magic {
                self = .database
            } else if count >= 8, CoverageData.isProfile(startingWith: start) {
                self = .profile
            }
        }
    }

    /// Files below `root` that still mention an old path.
    ///
    /// A file from `untouched` is not read if it still is as `patchTree` saw it: the patterns that
    /// were not found in it then include the ones looked for here. A profile, which `patchTree`
    /// leaves as it is, is listed only if `includesProfiles` is set. `listing` lists `root` as it
    /// is now; without it the tree is walked. Once `monitor` is cancelled, the files not yet begun
    /// are not read.
    ///
    /// A file from `recorded` that is still as `patchTree` left it is looked at only around the
    /// places its entry holds, and around the replacements written there, which reach `reach`
    /// bytes. Those are the places a seed index recorded, or for an `isScanned` entry the places
    /// where the scan that patched the file passed a beginning of the patterns it replaced. Pass
    /// them only if each of `patterns` begins with such a pattern, one the index recorded or one
    /// the scan searched for, so that it cannot occur anywhere else: `patchTree` records an entry
    /// only where that holds for the check it was given. Pass `packedHitsHold` only if the index
    /// recorded what each of `packed` is searched by; for an `isScanned` entry it is ignored and
    /// the packed paths are searched for in full. One that `patchTree` already checked with the
    /// same `patterns`, `packed` and `packedHitsHold` is not read again.
    static func leftovers(
        at root: String, patterns: [BytePattern], packed: [PackedStrings.Pattern] = [],
        untouched: [String: FileStamp] = [:], recorded: [String: RecordedPatch] = [:], reach: Int = 0,
        packedHitsHold: Bool = false, includesProfiles: Bool = true, scanTally: Tally? = nil,
        listing: TreeListing? = nil, monitor: Monitor = .none
    ) -> [String] {
        let files = (listing ?? TreeListing(root: root)).files
        let tally = Tally()
        let check = RecordedCheck(patterns: patterns, packed: packed, packedHitsHold: packedHitsHold)
        let counter = Monitor.Counter("leftovers", total: files.count, monitor: monitor)
        ScanPool.perform(iterations: files.count, scheduling: monitor.scheduling) { index in
            guard counter.begin() else { return }
            defer { counter.advance() }
            let file = files[index]
            if let stamp = untouched[file], stamp == FileStamp(path: file) { return }
            if let patch = recorded[file], patch.stamp == FileStamp(path: file) {
                if !patch.isChecked, check.finds(in: file, patch: patch, reach: reach) { tally.note(file) }
                return
            }
            if !includesProfiles, CoverageData.isProfile(fileAt: file) { return }
            if let found = try? FilePatcher.matches(of: patterns, inFileAt: file, tally: scanTally), !found.isEmpty {
                tally.note(file)
            } else if PackedStrings.mayOccur(in: file),
                let found = try? PackedStrings.matches(of: packed, inFileAt: file), !found.isEmpty
            {
                tally.note(file)
            }
        }
        return tally.notes.sorted()
    }

    /// `clonefile` stamps every cloned directory with the current time, and the build database
    /// records the modification time of directories that are task outputs (bundles, `.storyboardc`,
    /// frameworks). Gives each directory the time it has in the original; returns how many changed.
    /// `listing` lists `newRoot` as it is now; without it the tree is walked.
    ///
    /// The directories are done in any order and on several threads at once: setting the times of
    /// a directory changes nothing in the one that holds it.
    static func restoreDirectoryTimes(
        from oldRoot: String, to newRoot: String, mapping: PathMapping, listing: TreeListing? = nil,
        scheduling: RelocationPriority? = nil
    ) -> Int {
        let tally = Tally()
        let directories = (listing ?? TreeListing(root: newRoot)).directories
        ScanPool.perform(iterations: directories.count, scheduling: scheduling) { index in
            let directory = directories[index]
            // A directory may itself have been renamed, so its old path is derived, not assumed.
            let oldPath = mapping.reversing(in: directory)
            var oldInfo = stat(), newInfo = stat()
            guard oldPath.hasPrefix(oldRoot), lstat(oldPath, &oldInfo) == 0, lstat(directory, &newInfo) == 0,
                oldInfo.st_mode & S_IFMT == S_IFDIR
            else { return }
            if oldInfo.st_mtimespec.tv_sec == newInfo.st_mtimespec.tv_sec,
                oldInfo.st_mtimespec.tv_nsec == newInfo.st_mtimespec.tv_nsec
            {
                return
            }
            var times = [newInfo.st_atimespec, oldInfo.st_mtimespec]
            if utimensat(AT_FDCWD, directory, &times, 0) == 0 { tally.add("restored") }
        }
        return tally["restored"]
    }

    /// Gives every file in the new worktree that is byte-identical to its counterpart in the old
    /// worktree the old modification time, so build records keyed on mtime still match.
    ///
    /// Once `monitor` is cancelled, the files not yet begun, the directories and git's index are
    /// left as they are.
    static func syncSourceTimes(from oldRoot: String, to newRoot: String, tally: Tally, monitor: Monitor = .none) {
        let listing = TreeListing(root: newRoot, skipping: [".git", ".build", "DerivedData", ".worktrees"])
        let files = listing.files
        let counter = Monitor.Counter("source times", total: files.count, monitor: monitor)
        ScanPool.perform(iterations: files.count, scheduling: monitor.scheduling) { index in
            guard counter.begin() else { return }
            defer { counter.advance() }
            let newPath = files[index]
            // A worktree's `.git` is a file pointing at its own metadata.
            guard !newPath.hasSuffix("/.git") else { return }
            let oldPath = oldRoot + newPath.dropFirst(newRoot.count)
            var oldInfo = stat(), newInfo = stat()
            guard lstat(oldPath, &oldInfo) == 0, lstat(newPath, &newInfo) == 0,
                oldInfo.st_mode & S_IFMT == S_IFREG
            else {
                tally.add("sourcesOnlyInNew")
                return
            }
            guard oldInfo.st_size == newInfo.st_size,
                FileManager.default.contentsEqual(atPath: oldPath, andPath: newPath)
            else {
                tally.add("sourcesDiffering")
                tally.note("differs: \(newPath.dropFirst(newRoot.count + 1))")
                return
            }
            var times = [newInfo.st_atimespec, oldInfo.st_mtimespec]
            if utimensat(AT_FDCWD, newPath, &times, 0) == 0 { tally.add("sourcesSynced") }
        }
        // Directory listings are part of some build signatures too; deepest first so that
        // touching a child never disturbs a parent that was already set.
        for directory in listing.directories.sorted(by: { $0.count > $1.count }) where !monitor.isCancelled() {
            let oldPath = oldRoot + directory.dropFirst(newRoot.count)
            var oldInfo = stat(), newInfo = stat()
            guard lstat(oldPath, &oldInfo) == 0, lstat(directory, &newInfo) == 0 else { continue }
            var times = [newInfo.st_atimespec, oldInfo.st_mtimespec]
            utimensat(AT_FDCWD, directory, &times, 0)
        }
        guard !monitor.isCancelled() else { return }
        // The worktree itself and every submodule in it has an index of its own.
        let checkouts = Set([newRoot] + files.filter { $0.hasSuffix("/.git") }.map { String($0.dropLast(5)) })
        for checkout in checkouts.sorted() where refreshGitIndex(of: checkout) { tally.add("gitIndexesRefreshed") }
    }

    /// Lets git take note of the modification times that `syncSourceTimes` changed.
    ///
    /// Git keeps the size and the times of every tracked file in its index. A file whose times
    /// differ counts as possibly modified until git has compared it, and `git reset --hard`
    /// writes every such file again without comparing. That would give all of them a new
    /// modification time, and the next build would compile everything. Refreshing the index is
    /// what `git status` does as well; it changes no file of the checkout.
    ///
    /// Returns false if the folder is no git checkout or git did not run.
    static func refreshGitIndex(of checkout: String) -> Bool {
        let git = "/usr/bin/git"
        guard FileManager.default.fileExists(atPath: checkout + "/.git"),
            FileManager.default.isExecutableFile(atPath: git)
        else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        // Without `-q` a file that really is modified ends the refresh.
        process.arguments = ["-C", checkout, "update-index", "-q", "--refresh"]
        // A caller that runs inside a git hook has variables set that name another repository.
        process.environment = ProcessInfo.processInfo.environment.filter { !repositoryVariables.contains($0.key) }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard ChildProcesses.shared.start(process) else { return false }
        let identifier = process.processIdentifier
        let watchdog = DispatchWorkItem { kill(identifier, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: watchdog)
        ChildProcesses.shared.wait(for: process)
        watchdog.cancel()
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    /// The environment variables that tell git which repository to work on.
    private static let repositoryVariables: Set<String> = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR", "GIT_PREFIX",
        "GIT_NAMESPACE", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    ]
}
