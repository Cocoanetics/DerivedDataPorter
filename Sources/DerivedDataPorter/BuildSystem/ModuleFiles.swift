import Foundation

/// The files of a build folder that the module step changes, and what llbuild records of them:
/// precompiled modules under their new names, and modules written in place of the old ones.
extension ModuleRelocator {
    /// What llbuild remembers of a file: size and modification time, as it stores them.
    static func record(size: Int, time: timespec) -> [UInt8] {
        [UInt64(size), UInt64(time.tv_sec), UInt64(time.tv_nsec)].flatMap { value in
            (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }
    }

    /// The rules of a build that hold some records of files, all found in one pass over the rules.
    struct RecordHolders {
        /// By record, the rules that hold it.
        private var holders: [[UInt8]: [Int]] = [:]
        /// Records that a rule holds together with a checksum of the file's contents.
        private var checksummed: Set<[UInt8]> = []

        init(
            of records: [[UInt8]], in rules: [(id: Int64, key: [UInt8], value: [UInt8])],
            scheduling: RelocationPriority?
        ) {
            let records = Array(Set(records))
            guard !records.isEmpty else { return }
            let checksumLength = 32
            let found = Slots<[(record: Int, checksummed: Bool)]>(count: rules.count)
            ScanPool.perform(iterations: rules.count, scheduling: scheduling) { index in
                var hits: [(record: Int, checksummed: Bool)] = []
                rules[index].value.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    for (number, record) in records.enumerated() where bytes.count >= record.count {
                        var position = 0
                        while position <= bytes.count - record.count,
                            let hit = memmem(base + position, bytes.count - position, record, record.count)
                        {
                            let end = base.distance(to: hit) + record.count
                            let isChecksummed =
                                end + checksumLength > bytes.count
                                || bytes[end..<end + checksumLength].contains { $0 != 0 }
                            hits.append((number, isChecksummed))
                            position = end
                        }
                    }
                }
                if !hits.isEmpty { found.set(index, hits) }
            }
            for (index, hits) in found.all.enumerated() {
                for hit in hits ?? [] {
                    let record = records[hit.record]
                    if holders[record]?.last != index { holders[record, default: []].append(index) }
                    if hit.checksummed { checksummed.insert(record) }
                }
            }
        }

        /// Whether some rule holds the record, and none holds it together with a checksum of the
        /// file's contents, which could not be corrected.
        func canCorrect(_ record: [UInt8]) -> Bool { holders[record] != nil && !checksummed.contains(record) }

        /// The rules that hold the record, in their order.
        func rules(holding record: [UInt8]) -> [Int] { holders[record] ?? [] }
    }

    /// Gives precompiled modules their new names for plans on any thread, one plan at a time, and
    /// keeps what the listing is to learn of it.
    final class Renamer: @unchecked Sendable {
        private let lock = NSLock()
        private let root: String
        private var failed: Set<String> = []
        private var renamed: [String: String] = [:]
        private var links: [String] = []
        private var renames = 0

        init(root: String) { self.root = root }

        /// Listed files that have another name now, by the name they were listed with.
        var moved: [String: String] { lock.withLock { renamed } }
        /// Where a renamed file was, which is a link now.
        var linked: [String] { lock.withLock { links } }
        /// How many files were renamed.
        var count: Int { lock.withLock { renames } }

        /// Renames what is not there under its new name yet; returns whether every new name is there.
        func rename(_ pairs: [(old: String, new: String)]) -> Bool {
            lock.withLock {
                for pair in pairs where !FileManager.default.fileExists(atPath: pair.new) {
                    guard let moving = ModuleRelocator.move(pair.old, to: pair.new, below: root) else {
                        failed.insert(pair.new)
                        continue
                    }
                    renames += 1
                    // A link may lead there by `..`; the listing has every path as the tree has it.
                    let file = URL(fileURLWithPath: moving).standardized.path
                    // A file that an earlier rename here gave its name keeps the name it was listed with.
                    renamed[renamed.first(where: { $0.value == file })?.key ?? file] = pair.new
                    links.append(file)
                }
                return !pairs.contains { failed.contains($0.new) }
            }
        }
    }

    /// Gives a file of the build folder a new name and leaves the old name as a link to it.
    /// Returns where the file was, which is `old` unless that is a link already, or nil.
    static func move(_ old: String, to new: String, below root: String) -> String? {
        // Modules outside the build folder belong to other builds as well.
        guard old.hasPrefix(root + "/"), new.hasPrefix(root + "/") else { return nil }
        // The old name may be a link that an earlier move left. The file is what gets the new name:
        // a compiler that builds the module again replaces the file, and every name has to follow.
        var file = old
        for _ in 0..<16 {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: file) else { break }
            file = target.hasPrefix("/") ? target : (file as NSString).deletingLastPathComponent + "/" + target
        }
        guard file.hasPrefix(root + "/"), rename(file, new) == 0 else { return nil }
        let directory = (new as NSString).deletingLastPathComponent
        let isSibling = (file as NSString).deletingLastPathComponent == directory
        if symlink(isSibling ? (new as NSString).lastPathComponent : new, file) != 0 {
            // Without its old name the module would be missing wherever that name is still used.
            rename(new, file)
            return nil
        }
        return file
    }

    /// Which emitted module goes into each file. Two targets can have byte for byte the same old
    /// module, as a program and the variant its tests import can: each then finds the other's file
    /// as a copy of its own, and the files go to the first of them.
    struct Claims {
        private var modules: [String: [UInt8]] = [:]

        /// Gives `paths` to `module`; or, if another module has one of them already, whether that is
        /// the same module, which then is in place with it.
        mutating func claim(_ paths: [String], for module: [UInt8]) -> Bool? {
            let taken = paths.compactMap { modules[$0] }
            guard taken.isEmpty else { return taken.allSatisfy { $0 == module } }
            for path in paths { modules[path] = module }
            return nil
        }
    }

    /// Every Swift module file of a listing, by size.
    static func moduleFiles(in listing: TreeListing) -> [Int: [String]] {
        var result: [Int: [String]] = [:]
        for file in listing.files where file.hasSuffix(".swiftmodule") {
            var info = stat()
            if lstat(file, &info) == 0 { result[Int(info.st_size), default: []].append(file) }
        }
        return result
    }

    /// Replaces a file's contents and keeps its inode, permissions and times.
    static func overwrite(_ path: String, with bytes: [UInt8]) -> Bool {
        var info = stat()
        let descriptor = open(path, O_WRONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard fstat(descriptor, &info) == 0 else { return false }
        var written = 0
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return pwrite(descriptor, base + written, buffer.count - written, off_t(written))
            }
            guard count > 0 else { return false }
            written += count
        }
        var times = [info.st_atimespec, info.st_mtimespec]
        return ftruncate(descriptor, off_t(bytes.count)) == 0 && futimens(descriptor, &times) == 0
    }
}
