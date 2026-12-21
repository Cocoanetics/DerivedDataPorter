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

    /// Replaces the old paths in every file and symlink below `root`, and the hashes of old paths
    /// in the names of its files.
    ///
    /// Returns the files in which there was nothing to replace, each with its state at that time,
    /// so that the final check need not read them again.
    ///
    /// `renewingSignedCode` is for a folder that is not a fresh clone: its programs and libraries
    /// may have been run, and then they are replaced by patched clones instead of written to.
    /// Files it renames are noted in `listing`, which lists `root` otherwise.
    ///
    /// Once `monitor` is cancelled, the files not yet begun are left as they are.
    @discardableResult
    static func patchTree(
        at root: String, mapping: PathMapping, tally: Tally, renewingSignedCode: Bool = false,
        index: ScanIndex? = nil, sourceRoot: String? = nil, listing: TreeListing? = nil, monitor: Monitor = .none
    ) -> [String: FileStamp] {
        let listing = listing ?? TreeListing(root: root)
        let files = listing.files
        let hashes = mapping.hashes
        let patterns = mapping.bytePatterns
        let scanIndex = index.flatMap { $0.supports(patterns + hashes.patterns) ? $0 : nil }
        let packed = PackedStrings.patterns(for: mapping.pairs.filter { $0.old != $0.new })
        let stamps = Slots<FileStamp>(count: files.count)
        let counter = Monitor.Counter("files", total: files.count, monitor: monitor)
        let renames = Slots<String>(count: files.count)
        ScanPool.perform(iterations: files.count) { index in
            guard counter.begin() else { return }
            defer { counter.advance() }
            do {
                var file = files[index]
                let name = (file as NSString).lastPathComponent
                let newName = hashes.replacing(inName: name)
                if newName != name {
                    let renamed = (file as NSString).deletingLastPathComponent + "/" + newName
                    if rename(file, renamed) == 0 {
                        file = renamed
                        renames.set(index, renamed)
                        tally.add("renamedFiles")
                    }
                }
                // A database's sidecar files are folded into it when it is patched, never patched as bytes.
                if let sidecar = ["-wal", "-shm", "-journal"].first(where: file.hasSuffix),
                    SQLitePatcher.isDatabase(String(file.dropLast(sidecar.count)))
                {
                    return
                }
                let kind = Kind(of: file)
                // A profile finds the counters of a function by a hash of its name, and a name can
                // hold a path: with another path in it the counters are lost.
                if kind == .profile {
                    tally.add("profiles")
                    return
                }
                let isDatabase = kind == .database
                let skipScan =
                    !isDatabase
                    && scanIndex?.canSkip(
                        file: file, root: root, sourceRoot: sourceRoot) == true
                if skipScan { tally.add("indexedFiles") }
                var replaced =
                    isDatabase
                    ? try SQLitePatcher.patch(databaseAt: file, patterns: patterns, hashes: hashes)
                    : skipScan
                        ? 0
                        : try FilePatcher.patch(
                            fileAt: file, patterns: patterns, hashes: hashes, tally: tally,
                            renewingSignedCode: renewingSignedCode)
                if !isDatabase, PackedStrings.mayOccur(in: file) {
                    let repacked = try PackedStrings.patch(fileAt: file, patterns: packed)
                    tally.add("packedReplacements", repacked)
                    replaced += repacked
                }
                if isDatabase { tally.add("databases") }
                if replaced > 0 {
                    tally.add("patchedFiles")
                    tally.add("replacements", replaced)
                } else if !isDatabase, file == files[index], let stamp = FileStamp(path: file) {
                    stamps.set(index, stamp)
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
        var renamed: [String: String] = [:]
        for (file, name) in zip(files, renames.all) {
            if let name { renamed[file] = name }
        }
        if !renamed.isEmpty { listing.update(renamedFiles: renamed) }
        var untouched: [String: FileStamp] = [:]
        untouched.reserveCapacity(files.count)
        for (file, stamp) in zip(files, stamps.all) {
            if let stamp { untouched[file] = stamp }
        }
        return untouched
    }

    /// What a file is, as far as its first bytes tell and the way it is patched depends on it.
    private enum Kind {
        case database, profile, other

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
    static func leftovers(
        at root: String, patterns: [BytePattern], packed: [PackedStrings.Pattern] = [],
        untouched: [String: FileStamp] = [:], includesProfiles: Bool = true, scanTally: Tally? = nil,
        listing: TreeListing? = nil, monitor: Monitor = .none
    ) -> [String] {
        let files = (listing ?? TreeListing(root: root)).files
        let tally = Tally()
        let counter = Monitor.Counter("leftovers", total: files.count, monitor: monitor)
        ScanPool.perform(iterations: files.count) { index in
            guard counter.begin() else { return }
            defer { counter.advance() }
            let file = files[index]
            if let stamp = untouched[file], stamp == FileStamp(path: file) { return }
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
    static func restoreDirectoryTimes(
        from oldRoot: String, to newRoot: String, mapping: PathMapping, listing: TreeListing? = nil
    ) -> Int {
        var restored = 0
        let directories = (listing ?? TreeListing(root: newRoot)).directories
        for directory in directories.sorted(by: { $0.count > $1.count }) {
            // A directory may itself have been renamed, so its old path is derived, not assumed.
            let oldPath = mapping.reversing(in: directory)
            var oldInfo = stat(), newInfo = stat()
            guard oldPath.hasPrefix(oldRoot), lstat(oldPath, &oldInfo) == 0, lstat(directory, &newInfo) == 0,
                oldInfo.st_mode & S_IFMT == S_IFDIR
            else { continue }
            if oldInfo.st_mtimespec.tv_sec == newInfo.st_mtimespec.tv_sec,
                oldInfo.st_mtimespec.tv_nsec == newInfo.st_mtimespec.tv_nsec
            {
                continue
            }
            var times = [newInfo.st_atimespec, oldInfo.st_mtimespec]
            if utimensat(AT_FDCWD, directory, &times, 0) == 0 { restored += 1 }
        }
        return restored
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
        ScanPool.perform(iterations: files.count) { index in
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
        guard (try? process.run()) != nil else { return false }
        let identifier = process.processIdentifier
        let watchdog = DispatchWorkItem { kill(identifier, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    /// The environment variables that tell git which repository to work on.
    private static let repositoryVariables: Set<String> = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR", "GIT_PREFIX",
        "GIT_NAMESPACE", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    ]
}
