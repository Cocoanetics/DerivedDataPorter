import Foundation

/// Replaces byte patterns inside files in place, keeping inode, permissions and timestamps.
enum FilePatcher {
    /// The offsets at which each pattern and each path hash occurs in a file.
    static func matches(
        of patterns: [BytePattern], hashes: PathHashes = PathHashes(), inFileAt path: String
    ) throws -> [(offset: Int, pattern: BytePattern)] {
        try withMappedFile(at: path) { matches(of: patterns, hashes: hashes, in: $0) } ?? []
    }

    private static func matches(
        of patterns: [BytePattern], hashes: PathHashes, in bytes: UnsafeRawBufferPointer
    ) -> [(offset: Int, pattern: BytePattern)] {
        guard let base = bytes.baseAddress else { return [] }
        let size = bytes.count
        // Groups come longest pattern first; a shorter one must not touch a longer match. `found`
        // stays sorted by offset, so each group's hits are merged into it in one pass.
        var found: [Match] = []
        for group in groups(of: patterns) where group.needle.count <= size {
            var hits: [Match] = []
            var position = 0
            var claimed = 0
            while position <= size - group.needle.count,
                let hit = memmem(base + position, size - position, group.needle, group.needle.count)
            {
                let offset = base.distance(to: hit)
                let match = group.patterns.first { pattern in
                    offset + pattern.old.count <= size
                        && memcmp(base + offset, pattern.old, pattern.old.count) == 0
                        && pattern.accepts(bytes, at: offset)
                }
                guard let match else {
                    position = offset + 1
                    continue
                }
                position = offset + match.old.count
                while claimed < found.count, found[claimed].offset + found[claimed].pattern.old.count <= offset {
                    claimed += 1
                }
                if claimed == found.count || found[claimed].offset >= position { hits.append((offset, match)) }
            }
            if found.isEmpty {
                found = hits
            } else if !hits.isEmpty {
                found = merged(found, hits)
            }
        }
        let hashed = hashes.matches(in: bytes)
        if !hashed.isEmpty { found = found.isEmpty ? hashed : merged(found, hashed) }
        return found
    }

    /// Patterns that begin alike, searched together: the file is scanned once for what they have
    /// in common, and only at those places for each of them.
    private struct Group {
        var needle: [UInt8]
        var patterns: [BytePattern]
    }

    /// Two paths on one volume share a long beginning, and so do their JSON spellings. Searching
    /// for that beginning once instead of for each path halves the time a large build folder takes.
    private static func groups(of patterns: [BytePattern]) -> [Group] {
        let headLength = 8
        var groups: [Group] = []
        for pattern in patterns {
            let head = Array(pattern.old.prefix(headLength))
            if head.count == headLength, let index = groups.firstIndex(where: { $0.needle.starts(with: head) }) {
                let common = zip(groups[index].needle, pattern.old).prefix { $0 == $1 }.count
                groups[index].needle = Array(groups[index].needle.prefix(common))
                groups[index].patterns.append(pattern)
            } else {
                groups.append(Group(needle: pattern.old, patterns: [pattern]))
            }
        }
        return groups
    }

    private typealias Match = (offset: Int, pattern: BytePattern)

    private static func merged(_ left: [Match], _ right: [Match]) -> [Match] {
        var result: [Match] = []
        result.reserveCapacity(left.count + right.count)
        var leftIndex = 0, rightIndex = 0
        while leftIndex < left.count, rightIndex < right.count {
            if left[leftIndex].offset < right[rightIndex].offset {
                result.append(left[leftIndex])
                leftIndex += 1
            } else {
                result.append(right[rightIndex])
                rightIndex += 1
            }
        }
        result.append(contentsOf: left[leftIndex...])
        result.append(contentsOf: right[rightIndex...])
        return result
    }

    /// How far apart two replacements may be to share one write. Small enough that a large file
    /// with few matches keeps sharing its other blocks with the original it was cloned from.
    private static let blockSize = 64 * 1024

    /// Patches one regular file. Returns the number of replacements; `tally` gets what else was
    /// redone in the file.
    @discardableResult
    static func patch(
        fileAt path: String, patterns: [BytePattern], hashes: PathHashes = PathHashes(), tally: Tally? = nil
    ) throws -> Int {
        var mayHoldImages = false
        let found =
            try withMappedFile(at: path) { bytes -> [Match] in
                mayHoldImages = MachOFile.mayHoldImages(bytes)
                return matches(of: patterns, hashes: hashes, in: bytes)
            } ?? []
        // Coverage data holds paths compressed, where no search finds them.
        let hasCoverageData = mayHoldImages && CoverageData.isPresent(inFileAt: path)
        guard !found.isEmpty || hasCoverageData else { return 0 }

        try rewriting(fileAt: path) { descriptor in
            // Matches come sorted by offset. Neighbours are written together, one block at a time: a
            // manifest has hundreds of thousands of them, and a write call each is what takes the time.
            var index = 0
            var block: [UInt8] = []
            while index < found.count {
                let start = found[index].offset
                var end = start
                var last = index
                while last < found.count, found[last].offset < start + blockSize {
                    end = found[last].offset + found[last].pattern.new.count
                    last += 1
                }
                block = [UInt8](repeating: 0, count: end - start)
                guard pread(descriptor, &block, block.count, off_t(start)) == block.count else {
                    throw PorterError("Short read in \(path)")
                }
                for (offset, pattern) in found[index..<last] {
                    block.replaceSubrange((offset - start)..<(offset - start + pattern.new.count), with: pattern.new)
                }
                guard pwrite(descriptor, block, block.count, off_t(start)) == block.count else {
                    throw PorterError("Short write in \(path)")
                }
                index = last
            }
            if hasCoverageData {
                let coverage = CoverageData.relocate(
                    descriptor: descriptor, patterns: patterns, hashes: hashes, replaced: found)
                if coverage.rewritten > 0 {
                    tally?.add("coverageLists", coverage.rewritten)
                    tally?.add("coverageFiles")
                }
                if coverage.kept > 0 { tally?.add("coverageListsKept", coverage.kept) }
                if coverage.unknown > 0 { tally?.add("coverageUnknown", coverage.unknown) }
                if coverage.plainNames > 0 { tally?.add("coveragePlainNames") }
            }
            // A name with a path in it belongs at another place of the tables that a debugger finds names in.
            let names = DebugNames.rehash(descriptor: descriptor, replaced: found)
            if names.rewritten > 0 { tally?.add("nameTables", names.rewritten) }
            if names.unexplained > 0 { tally?.add("staleNameTables", names.unexplained) }
            // A patched executable, library or bundle needs its page hashes redone, or it will not load.
            if CodeSignature.rehash(descriptor: descriptor) { tally?.add("resignedFiles") }
        }
        return found.count
    }

    /// Opens a file for writing in place, whatever its permissions, and gives it back its
    /// permissions and times when `body` is done.
    static func rewriting(fileAt path: String, _ body: (Int32) throws -> Void) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw PorterError("Cannot stat \(path)") }
        let wasReadOnly = info.st_mode & S_IWUSR == 0
        if wasReadOnly { chmod(path, info.st_mode | S_IWUSR) }
        defer { if wasReadOnly { chmod(path, info.st_mode) } }

        let descriptor = open(path, O_RDWR)
        guard descriptor >= 0 else { throw PorterError("Cannot write \(path): \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }

        try body(descriptor)
        // The build system compares modification times down to the nanosecond.
        var times = [info.st_atimespec, info.st_mtimespec]
        guard futimens(descriptor, &times) == 0 else { throw PorterError("Cannot restore times of \(path)") }
    }

    /// Gives a file other contents, of any length. It keeps its inode, permissions and times.
    static func replaceContents(ofFileAt path: String, with bytes: [UInt8]) throws {
        try rewriting(fileAt: path) { descriptor in
            guard ftruncate(descriptor, 0) == 0, pwrite(descriptor, bytes, bytes.count, 0) == bytes.count else {
                throw PorterError("Cannot write \(path): \(String(cString: strerror(errno)))")
            }
        }
    }

    /// Re-points a symbolic link whose target mentions an old path.
    static func patch(symlinkAt path: String, mapping: PathMapping) throws -> Bool {
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: path)
        let replaced = mapping.replacing(in: target)
        guard replaced != target else { return false }
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: replaced)
        return true
    }
}

/// Maps a file into memory for reading. An empty file is not mapped, and the result is nil.
func withMappedFile<Result>(at path: String, _ body: (UnsafeRawBufferPointer) throws -> Result) throws -> Result? {
    let descriptor = open(path, O_RDONLY)
    guard descriptor >= 0 else { throw PorterError("Cannot open \(path): \(String(cString: strerror(errno)))") }
    defer { close(descriptor) }

    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw PorterError("Cannot stat \(path)") }
    let size = Int(info.st_size)
    guard size > 0 else { return nil }

    guard let base = mmap(nil, size, PROT_READ, MAP_PRIVATE, descriptor, 0), base != MAP_FAILED else {
        throw PorterError("Cannot map \(path): \(String(cString: strerror(errno)))")
    }
    defer { munmap(base, size) }
    return try body(UnsafeRawBufferPointer(start: base, count: size))
}

/// What shows that a file has not been written to, replaced or renamed since it was looked at.
struct FileStamp: Equatable, Sendable {
    let inode: UInt64
    let size: Int64
    let modified: Int64
    let changed: Int64

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        changed = Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)
    }
}

/// Lists everything below a directory, split by kind.
struct TreeListing {
    var files: [String] = []
    var symlinks: [String] = []
    var directories: [String] = []

    init(root: String, skipping skipped: Set<String> = []) {
        guard let stream = fts_open([strdup(root), nil], FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
        defer { fts_close(stream) }
        while let entry = fts_read(stream) {
            let path = String(cString: entry.pointee.fts_path)
            switch Int32(entry.pointee.fts_info) {
            case FTS_D:
                if skipped.contains(URL(fileURLWithPath: path).lastPathComponent) {
                    fts_set(stream, entry, FTS_SKIP)
                } else {
                    directories.append(path)
                }
            case FTS_F: files.append(path)
            case FTS_SL, FTS_SLNONE: symlinks.append(path)
            default: break
            }
        }
    }
}
