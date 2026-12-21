import Foundation

/// Paths that precompiled Clang modules and headers keep in packed form.
///
/// Such a file is an LLVM bitstream. Most of its strings are blobs, which a search for bytes
/// finds. The compiler's own options are not: the working directory, the module cache and the
/// header search paths are written one character per record operand, and an operand is stored
/// six bits at a time, five of them its value. A character of a path takes twelve bits that way,
/// starting at any bit of a byte, so the path is no run of bytes in the file. How many bits it
/// takes depends only on its length, which is why an equally long path replaces it in place.
enum PackedStrings {
    /// A path to find and what to write instead, for one position of its first bit in a byte.
    struct Pattern: Sendable {
        /// The bits of the old and of the new path, in the bytes they occupy.
        let old: [UInt8]
        let new: [UInt8]
        /// Which bits of those bytes belong to the path: all but some of the first and last byte.
        let mask: [UInt8]
        /// The first bit of the path within the first byte, and how many bits the path takes.
        let shift: Int
        let bitCount: Int
        /// How the names go on that begin with the folder's name and stand beside it, each
        /// character as the twelve bits it is written with. A path that goes on like one of them
        /// is that neighbour's, which has not moved.
        var siblings: [[UInt16]] = []

        /// The bytes that belong to the path entirely: what a file is searched for.
        var whole: Range<Int> {
            (mask[0] == 0xff ? 0 : 1)..<(mask[mask.count - 1] == 0xff ? mask.count : mask.count - 1)
        }

        /// Whether the path whose first byte is at `offset` goes on as the name of a neighbour.
        func namesSibling(in bytes: UnsafeRawBufferPointer, at offset: Int) -> Bool {
            guard !siblings.isEmpty else { return false }
            let start = offset * 8 + shift
            // A string is written as its length and then its characters. With its own length
            // before it the path is the whole string: the folder itself, whatever comes next.
            // The six bits before that length end a number if their flag is not set.
            let length = bitCount / 12
            let width = length < 32 ? 6 : 12
            let announced = length < 32 ? UInt16(length) : PackedStrings.unit(length)
            if PackedStrings.bits(width, at: start - width, in: bytes) == announced,
                (PackedStrings.bits(6, at: start - width - 6, in: bytes) ?? 0) & 0x20 == 0
            {
                return false
            }
            return siblings.contains { ending in
                ending.enumerated().allSatisfy { index, unit in
                    PackedStrings.bits(12, at: start + bitCount + 12 * index, in: bytes) == unit
                }
            }
        }
    }

    /// A shorter path could occur by chance; no checkout or build folder has one.
    private static let shortestPath = 8

    /// Whether a file can hold packed paths: a precompiled module or a precompiled header.
    static func mayOccur(in file: String) -> Bool {
        file.hasSuffix(".pcm") || file.hasSuffix(".pch") || file.hasSuffix(".gch")
    }

    /// The patterns that replace each old path by its new one, the longest path first.
    static func patterns(for pairs: [PathMapping.Pair]) -> [Pattern] {
        pairs
            .filter { $0.old.hasPrefix("/") && $0.old.utf8.count == $0.new.utf8.count }
            .sorted { $0.old.utf8.count > $1.old.utf8.count }
            .flatMap { pair -> [Pattern] in
                // A name with a control character in it is written another way; none has one.
                let siblings = pair.siblings.ofOld
                    .filter { $0.allSatisfy { $0 >= 0x20 } }
                    .map { $0.map { unit(Int($0)) } }
                return (0..<8).compactMap { shift in
                    guard let old = packed(Array(pair.old.utf8), shift: shift),
                        let new = packed(Array(pair.new.utf8), shift: shift)
                    else { return nil }
                    return Pattern(
                        old: old.bits, new: new.bits, mask: old.mask, shift: shift,
                        bitCount: 12 * pair.old.utf8.count, siblings: siblings)
                }
            }
    }

    /// Patterns that only find the old paths of the given folders, for searching without replacing.
    static func patterns(finding folders: [PathMapping.Pair]) -> [Pattern] {
        patterns(for: folders.map { PathMapping.Pair(old: $0.old, new: $0.old, siblings: $0.siblings) })
    }

    /// A number from 32 to 1023 as an operand: its low five bits with the flag that more follow,
    /// then the remaining ones. The characters of a path are such numbers, and so is its length.
    fileprivate static func unit(_ value: Int) -> UInt16 {
        UInt16(value & 0x1f) | 0x20 | UInt16(value >> 5) << 6
    }

    /// The `count` bits, sixteen at most, from bit `position` of `bytes` on; nil if they are not all there.
    fileprivate static func bits(_ count: Int, at position: Int, in bytes: UnsafeRawBufferPointer) -> UInt16? {
        guard position >= 0, position + count <= bytes.count * 8 else { return nil }
        var value: UInt32 = 0
        for index in 0...((position % 8 + count - 1) / 8) {
            value |= UInt32(bytes[position / 8 + index]) << UInt32(8 * index)
        }
        return UInt16(truncatingIfNeeded: value >> UInt32(position % 8)) & UInt16((1 << count) - 1)
    }

    /// The bits of `bytes` when each is written as an operand, the first bit at `shift` of a byte.
    private static func packed(_ bytes: [UInt8], shift: Int) -> (bits: [UInt8], mask: [UInt8])? {
        // A control character would take six bits instead of twelve; no path has one.
        guard bytes.count >= shortestPath, bytes.allSatisfy({ $0 >= 0x20 }) else { return nil }
        var bits = [UInt8](repeating: 0, count: (shift + 12 * bytes.count + 7) / 8)
        var mask = bits
        for (index, byte) in bytes.enumerated() {
            let operand = unit(Int(byte))
            for bit in 0..<12 {
                let position = shift + 12 * index + bit
                mask[position / 8] |= 1 << UInt8(position % 8)
                if operand >> UInt16(bit) & 1 == 1 { bits[position / 8] |= 1 << UInt8(position % 8) }
            }
        }
        return (bits, mask)
    }

    /// Where the patterns occur in a file, each with the offset of the first byte it touches.
    static func matches(
        of patterns: [Pattern], inFileAt path: String, hits: [Int]? = nil
    ) throws -> [(offset: Int, pattern: Pattern)] {
        try withMappedFile(at: path) { matches(of: patterns, in: $0, hits: hits) } ?? []
    }

    /// Where the patterns occur in `bytes`. With `hits`, in increasing order, only those places
    /// are looked at; they must include every place where the bytes a pattern is searched by
    /// begin, as `hits(of:in:)` records them.
    static func matches(
        of patterns: [Pattern], in bytes: UnsafeRawBufferPointer, hits: [Int]? = nil
    ) -> [(offset: Int, pattern: Pattern)] {
        guard let base = bytes.baseAddress else { return [] }
        var found: [(offset: Int, pattern: Pattern)] = []
        for pattern in patterns where pattern.old.count <= bytes.count {
            let whole = pattern.whole
            let needle = Array(pattern.old[whole])
            let last = pattern.old.count - 1
            func visit(_ hit: Int) {
                let offset = hit - whole.lowerBound
                guard offset >= 0, offset + pattern.old.count <= bytes.count,
                    bytes[offset] & pattern.mask[0] == pattern.old[0],
                    bytes[offset + last] & pattern.mask[last] == pattern.old[last],
                    !pattern.namesSibling(in: bytes, at: offset)
                else { return }
                // The longer paths were looked for first: a path inside one of them is part of it.
                let start = offset * 8 + pattern.shift
                let isInside = found.contains { other in
                    let otherStart = other.offset * 8 + other.pattern.shift
                    return start < otherStart + other.pattern.bitCount && otherStart < start + pattern.bitCount
                }
                if !isInside { found.append((offset, pattern)) }
            }
            if let hits {
                for hit in hits
                where hit + needle.count <= bytes.count && memcmp(base + hit, needle, needle.count) == 0 {
                    visit(hit)
                }
                continue
            }
            var position = 0
            while position <= bytes.count - needle.count,
                let hit = memmem(base + position, bytes.count - position, needle, needle.count)
            {
                position = base.distance(to: hit) + 1
                visit(base.distance(to: hit))
            }
        }
        return found
    }

    /// Every place in `bytes` where one of `needles` begins, in increasing order.
    static func hits(of needles: [[UInt8]], in bytes: UnsafeRawBufferPointer) -> [Int] {
        guard let base = bytes.baseAddress else { return [] }
        var found: [Int] = []
        for needle in needles where !needle.isEmpty {
            var position = 0
            while position <= bytes.count - needle.count,
                let hit = memmem(base + position, bytes.count - position, needle, needle.count)
            {
                found.append(base.distance(to: hit))
                position = base.distance(to: hit) + 1
            }
        }
        return Array(Set(found)).sorted()
    }

    /// Replaces the packed paths in one file. Returns the number of replacements. `hits` is as
    /// for `matches(of:in:hits:)`.
    @discardableResult
    static func patch(fileAt path: String, patterns: [Pattern], hits: [Int]? = nil) throws -> Int {
        let found = try matches(of: patterns, inFileAt: path, hits: hits)
        guard !found.isEmpty else { return 0 }
        try FilePatcher.rewriting(fileAt: path) { descriptor in
            for (offset, pattern) in found {
                var bytes = [UInt8](repeating: 0, count: pattern.old.count)
                guard pread(descriptor, &bytes, bytes.count, off_t(offset)) == bytes.count else {
                    throw PorterError("Short read in \(path)")
                }
                // The first and the last byte share their other bits with the neighbours.
                for index in bytes.indices {
                    bytes[index] = bytes[index] & ~pattern.mask[index] | pattern.new[index]
                }
                guard pwrite(descriptor, bytes, bytes.count, off_t(offset)) == bytes.count else {
                    throw PorterError("Short write in \(path)")
                }
            }
        }
        return found.count
    }
}
