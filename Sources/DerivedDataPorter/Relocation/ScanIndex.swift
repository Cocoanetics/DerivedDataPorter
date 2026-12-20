import Foundation

/// Negative results only: a hit is always inspected again, including its context. Stamps refer
/// to the immutable source, never to clone inode numbers. Unknown patterns force a full scan.
struct ScanIndex: Codable, Sendable {
    var schema = 1
    let patterns: Set<Data>
    let absent: [String: FileStamp]

    func supports(_ requested: [BytePattern]) -> Bool {
        schema == 1 && requested.allSatisfy { patterns.contains(Data($0.old)) }
    }

    func canSkip(file: String, root: String, sourceRoot: String?) -> Bool {
        guard let sourceRoot, file.hasPrefix(root + "/") else { return false }
        let relative = String(file.dropFirst(root.count))
        guard let stamp = absent[relative], stamp == FileStamp(path: sourceRoot + relative),
            let clone = FileStamp(path: file), clone.size == stamp.size, clone.modified == stamp.modified
        else { return false }
        return true
    }

    static func capture(root: String, patterns: [BytePattern], hashes: PathHashes = PathHashes()) -> ScanIndex {
        let files = TreeListing(root: root).files
        let stamps = Slots<FileStamp>(count: files.count)
        // Context and sibling rules depend on the destination. Index raw occurrences so a
        // destination can never turn a cached negative into a match.
        let prefixes = FilePatcher.searchPrefixes(of: patterns)
        ScanPool.perform(iterations: files.count) { index in
            let file = files[index]
            let before = FileStamp(path: file)
            let absent = try? withMappedFile(at: file) { bytes in
                // Compressed coverage paths need patching even without a plain byte match.
                guard !MachOFile.mayHoldImages(bytes), let base = bytes.baseAddress else { return false }
                return !prefixes.contains { prefix in
                    memmem(base, bytes.count, prefix, prefix.count) != nil
                } && hashes.matches(in: bytes).isEmpty
            }
            if absent == true, let before, before == FileStamp(path: file) { stamps.set(index, before) }
        }
        var absent: [String: FileStamp] = [:]
        for (file, stamp) in zip(files, stamps.all) {
            if let stamp { absent[String(file.dropFirst(root.count))] = stamp }
        }
        return ScanIndex(patterns: Set((patterns + hashes.patterns).map { Data($0.old) }), absent: absent)
    }
}
