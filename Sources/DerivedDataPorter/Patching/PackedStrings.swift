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

        /// The bytes that belong to the path entirely: what a file is searched for.
        var whole: Range<Int> {
            (mask[0] == 0xff ? 0 : 1)..<(mask[mask.count - 1] == 0xff ? mask.count : mask.count - 1)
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
            .flatMap { pair in
                (0..<8).compactMap { shift in
                    guard let old = packed(Array(pair.old.utf8), shift: shift),
                        let new = packed(Array(pair.new.utf8), shift: shift)
                    else { return nil }
                    return Pattern(
                        old: old.bits, new: new.bits, mask: old.mask, shift: shift, bitCount: 12 * pair.old.utf8.count)
                }
            }
    }

    /// Patterns that only find the given paths, for searching without replacing.
    static func patterns(finding paths: [String]) -> [Pattern] {
        patterns(for: paths.map { PathMapping.Pair(old: $0, new: $0) })
    }

    /// The bits of `bytes` when each is written as an operand, the first bit at `shift` of a byte.
    private static func packed(_ bytes: [UInt8], shift: Int) -> (bits: [UInt8], mask: [UInt8])? {
        // A control character would take six bits instead of twelve; no path has one.
        guard bytes.count >= shortestPath, bytes.allSatisfy({ $0 >= 0x20 }) else { return nil }
        var bits = [UInt8](repeating: 0, count: (shift + 12 * bytes.count + 7) / 8)
        var mask = bits
        for (index, byte) in bytes.enumerated() {
            // The low five bits with the flag that more follow, then the remaining three.
            let unit = UInt16(byte & 0x1f) | 0x20 | UInt16(byte >> 5) << 6
            for bit in 0..<12 {
                let position = shift + 12 * index + bit
                mask[position / 8] |= 1 << UInt8(position % 8)
                if unit >> UInt16(bit) & 1 == 1 { bits[position / 8] |= 1 << UInt8(position % 8) }
            }
        }
        return (bits, mask)
    }

    /// Where the patterns occur in a file, each with the offset of the first byte it touches.
    static func matches(of patterns: [Pattern], inFileAt path: String) throws -> [(offset: Int, pattern: Pattern)] {
        try withMappedFile(at: path) { bytes in
            guard let base = bytes.baseAddress else { return [] }
            var found: [(offset: Int, pattern: Pattern)] = []
            for pattern in patterns where pattern.old.count <= bytes.count {
                let whole = pattern.whole
                let needle = Array(pattern.old[whole])
                let last = pattern.old.count - 1
                var position = 0
                while position <= bytes.count - needle.count,
                    let hit = memmem(base + position, bytes.count - position, needle, needle.count)
                {
                    position = base.distance(to: hit) + 1
                    let offset = base.distance(to: hit) - whole.lowerBound
                    guard offset >= 0, offset + pattern.old.count <= bytes.count,
                        bytes[offset] & pattern.mask[0] == pattern.old[0],
                        bytes[offset + last] & pattern.mask[last] == pattern.old[last]
                    else { continue }
                    // The longer paths were looked for first: a path inside one of them is part of it.
                    let start = offset * 8 + pattern.shift
                    let isInside = found.contains { other in
                        let otherStart = other.offset * 8 + other.pattern.shift
                        return start < otherStart + other.pattern.bitCount && otherStart < start + pattern.bitCount
                    }
                    if !isInside { found.append((offset, pattern)) }
                }
            }
            return found
        } ?? []
    }

    /// Replaces the packed paths in one file. Returns the number of replacements.
    @discardableResult
    static func patch(fileAt path: String, patterns: [Pattern]) throws -> Int {
        let found = try matches(of: patterns, inFileAt: path)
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
