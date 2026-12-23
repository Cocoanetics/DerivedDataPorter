import Foundation

/// Replaces byte patterns inside files in place, keeping inode, permissions and timestamps.
enum FilePatcher {
    /// The offsets at which each pattern and each path hash occurs in a file.
    static func matches(
        of patterns: [BytePattern], hashes: PathHashes = PathHashes(), inFileAt path: String, tally: Tally? = nil
    ) throws -> [(offset: Int, pattern: BytePattern)] {
        try withMappedData(at: path) { bytes, data in
            tally?.add("scannedBytes", data.reduce(0) { $0 + $1.count })
            return matches(of: patterns, hashes: hashes, in: bytes, within: data)
        } ?? []
    }

    /// Where the patterns and the hashes occur in `bytes`, sorted by offset, found in one pass.
    ///
    /// `candidates`, in increasing order, are the only offsets looked at instead of all of them.
    /// They must include every offset at which the shared beginning of a group of the patterns or
    /// a hash stands, as `candidates(of:hashes:in:)` records them; then the result is the same.
    /// Without them, `data` are the ranges of `bytes` that may hold more than zeros, see
    /// `dataRanges(of:info:)`: a sparse file's holes are left unread.
    static func matches(
        of patterns: [BytePattern], hashes: PathHashes, in bytes: UnsafeRawBufferPointer, at candidates: [Int]? = nil,
        within data: [Range<Int>]? = nil
    ) -> [(offset: Int, pattern: BytePattern)] {
        scan(for: patterns, hashes: hashes, in: bytes, at: candidates, within: data).matches
    }

    /// What `matches` finds, and with `recording`, the offsets the search passed where the shared
    /// beginning of a group of the patterns or a hash stands: what `candidates(of:hashes:in:within:)`
    /// finds for `searchPrefixes(of: patterns)`, without a second pass. Nil where the search went
    /// another way and passed none.
    static func scan(
        for patterns: [BytePattern], hashes: PathHashes, in bytes: UnsafeRawBufferPointer, at candidates: [Int]? = nil,
        within data: [Range<Int>]? = nil, recording: Bool = false
    ) -> (matches: [(offset: Int, pattern: BytePattern)], candidates: [Int]?) {
        guard let base = bytes.baseAddress else { return ([], recording ? [] : nil) }
        let size = bytes.count
        let groups = groups(of: patterns).filter { $0.needle.count <= size }
        guard let anchors = AnchorScan(needles: groups.map(\.needle), hashes: !hashes.isEmpty) else {
            return (matchesOneByOne(of: patterns, hashes: hashes, in: bytes), nil)
        }
        // Every group and the hashes are searched for in the same pass. Each keeps its own place,
        // so each finds what a search for it alone would: after a match, it goes on behind it.
        var hits = [[Match]](repeating: [], count: groups.count)
        var resume = [Int](repeating: 0, count: groups.count)
        var hashed: [Match] = []
        var hashResume = 0
        var passed: [Int] = []
        func visit(_ offset: Int) {
            let first = bytes[offset]
            let second = bytes[offset + 1]
            var begins = false
            for (index, group) in groups.enumerated()
            where (recording || offset >= resume[index]) && group.needle[0] == first && group.needle[1] == second
                && offset + group.needle.count <= size
                && memcmp(base + offset, group.needle, group.needle.count) == 0
            {
                begins = true
                // Inside a match a beginning is recorded, not matched.
                guard offset >= resume[index] else { continue }
                let match = group.patterns.first { pattern in
                    offset + pattern.old.count <= size
                        && memcmp(base + offset, pattern.old, pattern.old.count) == 0
                        && pattern.accepts(bytes, at: offset)
                }
                if let match {
                    hits[index].append((offset, match))
                    resume[index] = offset + match.old.count
                }
            }
            let hash = recording || offset >= hashResume ? hashes.pattern(at: offset, in: bytes) : nil
            if let hash, offset >= hashResume {
                hashed.append((offset, hash))
                hashResume = offset + hash.old.count
            }
            if recording, begins || hash != nil { passed.append(offset) }
        }
        if let candidates {
            for offset in candidates where offset + 1 < size { visit(offset) }
        } else {
            anchors.forEachCandidate(in: bytes, within: data) { offset in
                visit(offset)
                return true
            }
        }
        // Groups come longest pattern first; a shorter one must not touch a longer match.
        var found: [Match] = []
        for groupHits in hits {
            found = merged(found, unclaimed(groupHits, by: found))
        }
        return (merged(found, hashed), recording ? passed : nil)
    }

    /// The same search one pattern group at a time, each with its own pass over the bytes. For
    /// patterns too short to have a pair of first bytes, and to compare the single pass against.
    static func matchesOneByOne(
        of patterns: [BytePattern], hashes: PathHashes, in bytes: UnsafeRawBufferPointer
    ) -> [(offset: Int, pattern: BytePattern)] {
        guard let base = bytes.baseAddress else { return [] }
        let size = bytes.count
        var found: [Match] = []
        for group in groups(of: patterns) where group.needle.count <= size {
            var hits: [Match] = []
            var position = 0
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
                hits.append((offset, match))
            }
            found = merged(found, unclaimed(hits, by: found))
        }
        return merged(found, hashes.matches(in: bytes))
    }

    /// Whether `bytes` may hold one of the strings or one of the hashes, in one pass.
    static func mayContain(_ needles: [[UInt8]], hashes: PathHashes, in bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        guard let scan = AnchorScan(needles: needles, hashes: !hashes.isEmpty) else {
            return needles.contains { memmem(base, bytes.count, $0, $0.count) != nil }
                || !hashes.matches(in: bytes).isEmpty
        }
        return scan.contains(in: bytes) { offset in
            needles.contains { needle in
                offset + needle.count <= bytes.count && memcmp(base + offset, needle, needle.count) == 0
            } || hashes.pattern(at: offset, in: bytes) != nil
        }
    }

    /// Every offset at which one of `needles` or one of the hashes begins, in increasing order,
    /// whatever stands around it. A search for patterns that begin with these needles, or for
    /// fewer hashes, finds nothing elsewhere. `data` are as for `matches(of:hashes:in:at:within:)`.
    static func candidates(
        of needles: [[UInt8]], hashes: PathHashes, in bytes: UnsafeRawBufferPointer, within data: [Range<Int>]? = nil
    ) -> [Int] {
        guard let base = bytes.baseAddress else { return [] }
        func begins(at offset: Int) -> Bool {
            needles.contains { needle in
                offset + needle.count <= bytes.count && memcmp(base + offset, needle, needle.count) == 0
            } || hashes.pattern(at: offset, in: bytes) != nil
        }
        guard let scan = AnchorScan(needles: needles, hashes: !hashes.isEmpty) else {
            return (0..<bytes.count).filter(begins(at:))
        }
        var found: [Int] = []
        scan.forEachCandidate(in: bytes, within: data) { offset in
            if begins(at: offset) { found.append(offset) }
            return true
        }
        return found
    }

    /// Whether one of `patterns` occurs near one of `candidates`: so that it overlaps the `reach`
    /// bytes from a candidate on. Each of the patterns begins with a needle that `candidates` were
    /// recorded for, before something of at most `reach` bytes was written at some of them: then
    /// this finds what a search through all of `bytes` finds.
    static func contains(
        _ patterns: [BytePattern], near candidates: [Int], reach: Int, in bytes: UnsafeRawBufferPointer
    ) -> Bool {
        guard let base = bytes.baseAddress, let longest = patterns.map(\.old.count).max() else { return false }
        // Places that a pattern overlapping the reach of a candidate can begin at, merged where they meet.
        var ranges: [Range<Int>] = []
        for candidate in candidates {
            let range = max(0, candidate - longest + 1)..<min(bytes.count, candidate + reach)
            if let last = ranges.last, last.upperBound >= range.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else if !range.isEmpty {
                ranges.append(range)
            }
        }
        return ranges.contains { range in
            patterns.contains { pattern in
                var position = range.lowerBound
                let end = min(bytes.count, range.upperBound + pattern.old.count - 1)
                while position + pattern.old.count <= end,
                    let hit = memmem(base + position, end - position, pattern.old, pattern.old.count)
                {
                    let offset = base.distance(to: hit)
                    if pattern.accepts(bytes, at: offset) { return true }
                    position = offset + 1
                }
                return false
            }
        }
    }

    /// The hits, sorted by offset, that overlap none of the matches already `found`.
    private static func unclaimed(_ hits: [Match], by found: [Match]) -> [Match] {
        guard !found.isEmpty else { return hits }
        var claimed = 0
        return hits.filter { hit in
            while claimed < found.count, found[claimed].offset + found[claimed].pattern.old.count <= hit.offset {
                claimed += 1
            }
            return claimed == found.count || found[claimed].offset >= hit.offset + hit.pattern.old.count
        }
    }

    /// Patterns that begin alike, searched together: the file is scanned once for what they have
    /// in common, and only at those places for each of them.
    private struct Group {
        var needle: [UInt8]
        var patterns: [BytePattern]
    }

    /// A negative result for every shared prefix proves no pattern occurs. Positive results
    /// remain candidates; the index need not allocate every match in a large manifest.
    static func searchPrefixes(of patterns: [BytePattern]) -> [[UInt8]] {
        groups(of: patterns).map(\.needle)
    }

    /// Two paths on one volume share a long beginning, and so do their JSON spellings. Searching
    /// for that beginning once instead of for each path halves the time a large build folder takes.
    private static func groups(of patterns: [BytePattern]) -> [Group] {
        let headLength = 8
        var groups: [Group] = []
        // The matches of a file hold its patterns, and the file is patched on one thread of many.
        for pattern in patterns.map({ $0.unshared() }) {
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
        guard !left.isEmpty else { return right }
        guard !right.isEmpty else { return left }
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
    ///
    /// With `renewingSignedCode`, a file of signed code is not written to but replaced by a
    /// patched clone of itself, see `renew(fileAt:)`. That is for a folder whose files may have
    /// been run where they lie; a fresh clone of a build folder holds none that were.
    ///
    /// With `recorded`, what a seed index knows of the file as it is: only the recorded candidates
    /// are looked at, so only the pages around them are read, and coverage data is not looked for
    /// where the index found none.
    ///
    /// Without it, the file is scanned in full, and `scanned` is called before anything is written
    /// with what a seed index would have recorded of the file as it was: the offsets where a shared
    /// beginning of the patterns or a path hash stands, and whether it holds coverage data.
    @discardableResult
    static func patch(
        fileAt path: String, patterns: [BytePattern], hashes: PathHashes = PathHashes(), tally: Tally? = nil,
        renewingSignedCode: Bool = false, recorded: ScanIndex.Entry? = nil,
        scanned: ((_ candidates: [Int], _ hasCoverageData: Bool) -> Void)? = nil
    ) throws -> Int {
        var mayHoldImages = false
        var passed: [Int]?
        let found =
            try withMappedData(at: path) { bytes, data -> [Match] in
                mayHoldImages = MachOFile.mayHoldImages(bytes)
                if let recorded { return matches(of: patterns, hashes: hashes, in: bytes, at: recorded.candidates) }
                tally?.add("scannedBytes", data.reduce(0) { $0 + $1.count })
                let result = scan(for: patterns, hashes: hashes, in: bytes, within: data, recording: scanned != nil)
                passed = result.candidates
                return result.matches
            } ?? []
        // Coverage data holds paths compressed, where no search finds them.
        let hasCoverageData =
            mayHoldImages && (recorded.map(\.hasCoverageData) ?? CoverageData.isPresent(inFileAt: path))
        if recorded == nil, let scanned, let passed { scanned(passed, hasCoverageData) }
        guard !found.isEmpty || hasCoverageData else { return 0 }
        if renewingSignedCode, mayHoldImages, CodeSignature.isPresent(inFileAt: path), renew(fileAt: path) {
            tally?.add("renewedFiles")
        }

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

    /// One at a time: two files of a folder must not put the folder's time back over each other.
    private static let renewal = NSLock()

    /// Puts a clone of a file in its place: the same contents, permissions and times, in a file
    /// that the system has never run. Returns whether it did.
    ///
    /// The system remembers the signature of a program or library it runs, and it remembers it
    /// for the file, not for the path. Bytes that are replaced in that file no longer hash to
    /// what the system remembers, even once the signature in the file is redone, and the system
    /// ends the program the next time it is started. So such a file is left as it is. The file
    /// that takes its place is the one that is patched, and a program that still runs keeps the
    /// file it was started from.
    @discardableResult
    static func renew(fileAt path: String) -> Bool {
        let folder = (path as NSString).deletingLastPathComponent
        let spare = folder + "/.ddporter-" + UUID().uuidString
        renewal.lock()
        defer { renewal.unlock() }
        var file = stat()
        var parent = stat()
        guard lstat(path, &file) == 0, file.st_mode & S_IFMT == S_IFREG, lstat(folder, &parent) == 0 else {
            return false
        }
        // Where the volume makes no clones, a copy with all that a clone keeps.
        guard clonefile(path, spare, 0) == 0 || copyfile(path, spare, nil, copyfile_flags_t(COPYFILE_ALL)) == 0,
            rename(spare, path) == 0
        else {
            unlink(spare)
            return false
        }
        var times = [file.st_atimespec, file.st_mtimespec]
        utimensat(AT_FDCWD, path, &times, 0)
        // The folder keeps its time as well: the build system records it for a bundle it made.
        times = [parent.st_atimespec, parent.st_mtimespec]
        utimensat(AT_FDCWD, folder, &times, 0)
        return true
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
    try withMappedData(at: path) { bytes, _ in try body(bytes) }
}

/// Maps a file into memory for reading, as `withMappedFile` does, and passes along the ranges of
/// it that hold data, see `dataRanges(of:info:)`.
func withMappedData<Result>(
    at path: String, _ body: (UnsafeRawBufferPointer, _ data: [Range<Int>]) throws -> Result
) throws -> Result? {
    let descriptor = open(path, O_RDONLY)
    guard descriptor >= 0 else { throw PorterError("Cannot open \(path): \(String(cString: strerror(errno)))") }
    defer { close(descriptor) }

    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw PorterError("Cannot stat \(path)") }
    let size = Int(info.st_size)
    guard size > 0 else { return nil }

    // A signed program that was changed in its file since the system ran it no longer hashes to
    // what the system remembers of it, and the system ends a process that reads such a page
    // through a mapping. This mapping asks for the bytes as they are.
    let flags = MAP_PRIVATE | MAP_RESILIENT_CODESIGN
    guard let base = mmap(nil, size, PROT_READ, flags, descriptor, 0), base != MAP_FAILED else {
        throw PorterError("Cannot map \(path): \(String(cString: strerror(errno)))")
    }
    defer { munmap(base, size) }
    return try body(UnsafeRawBufferPointer(start: base, count: size), dataRanges(of: descriptor, info: info))
}

/// The ranges of an open file that hold data, in increasing order. The rest are holes, which
/// read as zeros. The compilation caches of a build are files of many gigabytes that are almost
/// all holes: reading them through would fill memory with pages of zeros and take seconds.
///
/// A file that has a block for each of its bytes, a compressed file, and one whose holes the
/// volume does not tell are a single range.
///
/// The ranges lie within the size in `info`, which is that of the mapping: data that another
/// process writes past it meanwhile is not part of the mapping, and is left out.
func dataRanges(of descriptor: Int32, info: stat) -> [Range<Int>] {
    let size = Int(info.st_size)
    let whole = size > 0 ? [0..<size] : []
    guard Int(info.st_blocks) * 512 < size, info.st_flags & UInt32(UF_COMPRESSED) == 0 else { return whole }
    var ranges: [Range<Int>] = []
    var position = 0
    while position < size {
        let start = lseek(descriptor, off_t(position), SEEK_DATA)
        guard start >= 0 else { return errno == ENXIO ? ranges : whole }
        guard Int(start) < size else { return ranges }
        let end = lseek(descriptor, start, SEEK_HOLE)
        guard end > start else { return whole }
        ranges.append(Int(start)..<min(Int(end), size))
        position = Int(end)
    }
    return ranges
}

/// What shows that a file has not been written to, replaced or renamed since it was looked at.
struct FileStamp: Codable, Equatable, Sendable {
    let inode: UInt64
    let size: Int64
    let modified: Int64
    let changed: Int64

    init(inode: UInt64, size: Int64, modified: Int64, changed: Int64) {
        self.inode = inode
        self.size = size
        self.modified = modified
        self.changed = changed
    }

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        self.init(info)
    }

    init(_ info: stat) {
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        changed = Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)
    }
}

/// Lists everything below a directory, split by kind.
///
/// A relocation walks its tree once. The steps that rename, add or remove entries take note of it
/// here, so that the steps after them see the tree as it is without walking it again.
final class TreeListing {
    private(set) var files: [String] = []
    /// The state of each of `files` when the tree was walked, which the walk learns anyway. A file
    /// renamed or added since, or renamed in place of a listed one, has none.
    private(set) var stamps: [FileStamp?] = []
    private(set) var symlinks: [String] = []
    private(set) var directories: [String] = []

    init(root: String, skipping skipped: Set<String> = []) {
        guard let stream = fts_open([strdup(root), nil], FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
        defer { fts_close(stream) }
        while let entry = fts_read(stream) {
            let path = String(cString: entry.pointee.fts_path)
            switch Int32(entry.pointee.fts_info) {
            case FTS_D:
                if skipped.contains((path as NSString).lastPathComponent) {
                    fts_set(stream, entry, FTS_SKIP)
                } else {
                    directories.append(path)
                }
            case FTS_F:
                files.append(path)
                stamps.append(entry.pointee.fts_statp.map { FileStamp($0.pointee) })
            case FTS_SL, FTS_SLNONE: symlinks.append(path)
            default: break
            }
        }
    }

    /// Takes note of what changed since the tree was listed: files that were renamed, entries of
    /// any kind that were removed, and what was added. A directory in `removedTrees` takes
    /// everything below it along. The new name of a file is listed even if its old one was not.
    func update(
        renamedFiles renamed: [String: String] = [:], removed: Set<String> = [], removedTrees: [String] = [],
        addedFiles: [String] = [], addedSymlinks: [String] = []
    ) {
        let trees = removedTrees.map { $0 + "/" }
        func keeps(_ path: String) -> Bool {
            !removed.contains(path) && !removedTrees.contains(path) && !trees.contains(where: path.hasPrefix)
        }
        let linked = Set(addedSymlinks)
        let filed = Set(addedFiles).union(renamed.values)
        var kept: [(path: String, stamp: FileStamp?)] = []
        kept.reserveCapacity(files.count + filed.count)
        for (file, stamp) in zip(files, stamps) where keeps(file) {
            if let name = renamed[file] {
                kept.append((name, nil))
            } else {
                // A file renamed in place of a listed one is not the file that was walked.
                kept.append((file, filed.contains(file) ? nil : stamp))
            }
        }
        if !linked.isEmpty { kept.removeAll { linked.contains($0.path) } }
        kept += (addedFiles + renamed.values).map { ($0, nil) }
        if !renamed.isEmpty || !addedFiles.isEmpty {
            // A file renamed in place of another one replaced it.
            var seen: Set<String> = []
            seen.reserveCapacity(kept.count)
            kept = kept.filter { seen.insert($0.path).inserted }
        }
        files = kept.map(\.path)
        stamps = kept.map(\.stamp)
        symlinks = symlinks.filter { keeps($0) && !filed.contains($0) && !linked.contains($0) } + addedSymlinks
        if !removed.isEmpty || !removedTrees.isEmpty { directories.removeAll { !keeps($0) } }
    }
}
