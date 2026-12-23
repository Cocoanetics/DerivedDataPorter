import Foundation

/// Where in each file of an immutable seed a path may stand, so that a relocation of a clone of it
/// opens only the files that hold one and looks only at those places.
///
/// It records raw occurrences: every offset at which the beginning that a group of patterns shares
/// or a path hash stands, whatever comes before or after it. Context and sibling rules depend on
/// the destination, so a relocation checks each recorded place again, as a full scan would, and
/// finds what a full scan finds. Stamps refer to the immutable source, never to clone inode
/// numbers. A file the index does not list, or that changed since, is scanned in full, and so is
/// every file when a relocation looks for a pattern the index did not record.
struct ScanIndex: Sendable {
    static let schema: UInt32 = 2
    private static let magic = Array("DDPI".utf8)

    /// What the index knows of one file.
    struct Entry: Sendable, Equatable {
        let stamp: FileStamp
        var kind = Relocator.Kind.other
        /// Whether it holds coverage data, whose paths are compressed where no search finds them.
        var hasCoverageData = false
        /// Where a shared beginning of the patterns or a path hash begins, in increasing order.
        var candidates: [Int] = []
        /// In a precompiled module or header: where the bytes of a packed path may begin.
        var packedHits: [Int] = []

        /// Whether the file holds nothing that a relocation replaces. A precompiled module or
        /// header may hold a packed path unless `packedHitsHold`: the index recorded what the
        /// relocation's packed paths are searched by.
        func holdsNothing(at file: String, packedHitsHold: Bool) -> Bool {
            kind == .other && candidates.isEmpty && !hasCoverageData
                && (!PackedStrings.mayOccur(in: file) || packedHitsHold && packedHits.isEmpty)
        }
    }

    /// The patterns and path hashes whose occurrences are recorded.
    let patterns: Set<Data>
    /// The bytes that packed paths are searched for by.
    let packed: Set<Data>
    /// By path relative to the root, beginning with "/".
    let files: [String: Entry]
    /// The seed that `files` were checked against, see `validated(against:)`.
    private(set) var validatedRoot: String?

    /// Whether every occurrence of the requested patterns is among the recorded ones.
    func supports(_ requested: [BytePattern]) -> Bool {
        requested.allSatisfy { patterns.contains(Data($0.old)) }
    }

    /// Whether every occurrence of the packed patterns is among the recorded ones.
    func supports(packed requested: [PackedStrings.Pattern]) -> Bool {
        requested.allSatisfy { packed.contains(Data($0.old[$0.whole])) }
    }

    /// Whether each of `searched` begins with a recorded pattern, so that it can only occur where
    /// one of those does: at a recorded offset.
    func covers(_ searched: [BytePattern]) -> Bool {
        searched.allSatisfy { pattern in patterns.contains { pattern.old.starts(with: $0) } }
    }

    /// The index with only the entries of the files that are in `sourceRoot` as they were indexed.
    /// A clone of the seed taken before this holds in those files what the index recorded.
    ///
    /// The seed is walked once instead of each of its files being looked up on its own: the walk
    /// learns their states anyway, and a lookup each took a sixth of a relocation's file work.
    func validated(against sourceRoot: String) -> ScanIndex {
        guard validatedRoot != sourceRoot else { return self }
        var kept: [String: Entry] = [:]
        kept.reserveCapacity(files.count)
        if let stream = fts_open([strdup(sourceRoot), nil], FTS_PHYSICAL | FTS_NOCHDIR, nil) {
            defer { fts_close(stream) }
            while let found = fts_read(stream) {
                guard Int32(found.pointee.fts_info) == FTS_F, let info = found.pointee.fts_statp else { continue }
                let relative = String(String(cString: found.pointee.fts_path).dropFirst(sourceRoot.count))
                if let entry = files[relative], entry.stamp == FileStamp(info.pointee) { kept[relative] = entry }
            }
        }
        var result = ScanIndex(patterns: patterns, packed: packed, files: kept)
        result.validatedRoot = sourceRoot
        return result
    }

    /// The entry of `file` below `root`, which `clonedAs` is its path now, if the clone is still as it
    /// was cloned. Also the clone's stamp, which is `cloned` if the caller knows it. Only for an index
    /// `validated(against:)` the seed that `root` is a clone of.
    func entry(for file: String, clonedAs path: String, root: String, cloned: FileStamp? = nil) -> (Entry, FileStamp)? {
        guard validatedRoot != nil, file.hasPrefix(root + "/") else { return nil }
        let relative = String(file.dropFirst(root.count))
        guard let entry = files[relative], let clone = cloned ?? FileStamp(path: path),
            clone.size == entry.stamp.size, clone.modified == entry.stamp.modified
        else { return nil }
        return (entry, clone)
    }

    static func capture(
        root: String, patterns: [BytePattern], hashes: PathHashes = PathHashes(), packed: [PackedStrings.Pattern] = []
    ) -> ScanIndex {
        let files = TreeListing(root: root).files
        let entries = Slots<Entry>(count: files.count)
        // Context and sibling rules depend on the destination. Index raw occurrences so a
        // destination can never turn a cached negative into a match.
        let prefixes = FilePatcher.searchPrefixes(of: patterns)
        let packedNeedles = Array(Set(packed.map { Array($0.old[$0.whole]) }))
        // Preparing an index is never urgent: relocations running meanwhile get every worker.
        ScanPool.perform(iterations: files.count, priority: .background) { index in
            let file = files[index]
            guard let before = FileStamp(path: file) else { return }
            var entry = Entry(stamp: before, kind: Relocator.Kind(of: file))
            if entry.kind == .other {
                let read: Void? = try? withMappedData(at: file) { bytes, data in
                    entry.hasCoverageData = MachOFile.mayHoldImages(bytes) && CoverageData.isPresent(inFileAt: file)
                    entry.candidates = FilePatcher.candidates(of: prefixes, hashes: hashes, in: bytes, within: data)
                    if PackedStrings.mayOccur(in: file) {
                        entry.packedHits = PackedStrings.hits(of: packedNeedles, in: bytes)
                    }
                }
                // An empty file is not mapped and holds nothing; one that cannot be read is not indexed.
                guard read != nil || before.size == 0 else { return }
            }
            if before == FileStamp(path: file) { entries.set(index, entry) }
        }
        var recorded: [String: Entry] = [:]
        recorded.reserveCapacity(files.count)
        for (file, entry) in zip(files, entries.all) {
            if let entry { recorded[String(file.dropFirst(root.count))] = entry }
        }
        return ScanIndex(
            patterns: Set((patterns + hashes.patterns).map { Data($0.old) }),
            packed: Set(packedNeedles.map { Data($0) }), files: recorded)
    }
}

extension ScanIndex {
    /// The index as bytes: a magic number and the schema, the patterns, the packed needles, then
    /// each file with its stamp, its kind and its offsets, each offset as the distance from the one
    /// before it. Numbers are LEB128 varints except for the stamps.
    func encoded() -> Data {
        var data = Data(Self.magic)
        data.appendFixed(UInt64(Self.schema), bytes: 4)
        for set in [patterns, packed] {
            data.appendVarint(set.count)
            for value in set.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                data.appendVarint(value.count)
                data.append(value)
            }
        }
        data.appendVarint(files.count)
        for (path, entry) in files {
            let name = Data(path.utf8)
            data.appendVarint(name.count)
            data.append(name)
            for value in [
                entry.stamp.inode, UInt64(bitPattern: entry.stamp.size),
                UInt64(bitPattern: entry.stamp.modified), UInt64(bitPattern: entry.stamp.changed),
            ] {
                data.appendFixed(value, bytes: 8)
            }
            data.append(entry.kind.rawValue | (entry.hasCoverageData ? 0x80 : 0))
            for offsets in [entry.candidates, entry.packedHits] {
                data.appendVarint(offsets.count)
                var previous = 0
                for offset in offsets {
                    data.appendVarint(offset - previous)
                    previous = offset
                }
            }
        }
        return data
    }

    /// Reads what `encoded()` wrote; throws for anything else, including an index of another schema.
    init(data: Data) throws {
        var reader = Reader(bytes: [UInt8](data))
        guard try reader.take(Self.magic.count) == Self.magic, try reader.fixed(4) == UInt64(Self.schema) else {
            throw PorterError("Not a scan index of schema \(Self.schema)")
        }
        var sets: [Set<Data>] = []
        for _ in 0..<2 {
            var set: Set<Data> = []
            for _ in 0..<(try reader.count()) { set.insert(Data(try reader.take(try reader.varint()))) }
            sets.append(set)
        }
        var files: [String: Entry] = [:]
        let count = try reader.count()
        files.reserveCapacity(count)
        for _ in 0..<count {
            let path = String(decoding: try reader.take(try reader.varint()), as: UTF8.self)
            let stamp = FileStamp(
                inode: try reader.fixed(8), size: Int64(bitPattern: try reader.fixed(8)),
                modified: Int64(bitPattern: try reader.fixed(8)), changed: Int64(bitPattern: try reader.fixed(8)))
            let flags = try reader.take(1)[0]
            guard let kind = Relocator.Kind(rawValue: flags & 0x7f) else { throw PorterError("Unknown kind of file") }
            var lists: [[Int]] = []
            for _ in 0..<2 {
                var offsets: [Int] = []
                let count = try reader.count()
                offsets.reserveCapacity(count)
                var previous = 0
                for _ in 0..<count {
                    let (offset, overflow) = previous.addingReportingOverflow(try reader.varint())
                    // An offset lies inside the file: later arithmetic on it cannot overflow.
                    guard !overflow, offset < stamp.size else { throw PorterError("Offset outside its file") }
                    previous = offset
                    offsets.append(offset)
                }
                lists.append(offsets)
            }
            files[path] = Entry(
                stamp: stamp, kind: kind, hasCoverageData: flags & 0x80 != 0, candidates: lists[0],
                packedHits: lists[1])
        }
        self.init(patterns: sets[0], packed: sets[1], files: files)
    }

    private struct Reader {
        let bytes: [UInt8]
        var position = 0

        mutating func take(_ count: Int) throws -> [UInt8] {
            guard count >= 0, count <= bytes.count - position else { throw PorterError("Truncated scan index") }
            defer { position += count }
            return Array(bytes[position..<position + count])
        }

        mutating func fixed(_ count: Int) throws -> UInt64 {
            try take(count).reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        /// A number of things that follow, each taking at least a byte: no more than the bytes left.
        mutating func count() throws -> Int {
            let count = try varint()
            guard count <= bytes.count - position else { throw PorterError("Truncated scan index") }
            return count
        }

        /// Never negative: at most 63 bits are read.
        mutating func varint() throws -> Int {
            var value = 0
            var shift = 0
            while true {
                guard position < bytes.count, shift < 63 else { throw PorterError("Truncated scan index") }
                let byte = bytes[position]
                position += 1
                value |= Int(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
        }
    }
}

extension Data {
    fileprivate mutating func appendVarint(_ value: Int) {
        var value = UInt64(value)
        while value >= 0x80 {
            append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        append(UInt8(value))
    }

    /// Little-endian.
    fileprivate mutating func appendFixed(_ value: UInt64, bytes: Int) {
        for index in 0..<bytes { append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))) }
    }
}
