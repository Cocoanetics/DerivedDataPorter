/// Finds the places where any of several byte strings, or a path hash, may begin, in one pass over
/// the data instead of one pass for each string.
///
/// Each byte is looked up in a table of the bytes a string or a hash begins with; only where it is
/// one is the pair it starts looked up in a set of the strings' first two bytes, and a hash's `-`
/// and first digit. The caller compares the rest. The paths of one relocation begin with few
/// distinct pairs, `/U` and `\/` say. Measured on the build folder of a large project, this pass
/// is about four times faster than one `memmem` for each of three strings; vector comparisons
/// with Swift's SIMD types were slower than either.
struct AnchorScan {
    /// Whether a byte begins a string or a hash.
    private var firsts = [Bool](repeating: false, count: 256)
    /// A bit for each pair of bytes that begins a string or a hash, the first byte high.
    private var pairs = [UInt64](repeating: 0, count: 65_536 / 64)

    /// Nil if a string is shorter than two bytes; such a string has no pair to look for.
    init?(needles: [[UInt8]], hashes: Bool) {
        for needle in needles {
            guard needle.count >= 2 else { return nil }
            insert(needle[0], needle[1])
        }
        if hashes {
            for digit in "0123456789abcdef".utf8 { insert(UInt8(ascii: "-"), digit) }
        }
    }

    private mutating func insert(_ first: UInt8, _ second: UInt8) {
        firsts[Int(first)] = true
        let key = Int(first) << 8 | Int(second)
        pairs[key >> 6] |= 1 << UInt64(key & 63)
    }

    /// Calls `candidate` with every offset where a string's first two bytes or a hash's `-` and
    /// first digit stand, in increasing order, until it returns false. The caller checks the rest.
    ///
    /// `data`, in increasing order, are the ranges of `bytes` that may hold something other than
    /// zeros, see `dataRanges(of:info:)`. Where no string begins with a zero, only they are looked at,
    /// so that the pages of the rest are never read.
    func forEachCandidate(
        in bytes: UnsafeRawBufferPointer, within data: [Range<Int>]? = nil, _ candidate: (Int) -> Bool
    ) {
        guard bytes.count >= 2 else { return }
        let ranges = firsts[0] ? [0..<bytes.count] : data ?? [0..<bytes.count]
        firsts.withUnsafeBufferPointer { firsts in
            pairs.withUnsafeBufferPointer { pairs in
                for range in ranges {
                    for offset in range.clamped(to: 0..<bytes.count - 1) where firsts[Int(bytes[offset])] {
                        let key = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                        guard pairs[key >> 6] & 1 << UInt64(key & 63) != 0 else { continue }
                        guard candidate(offset) else { return }
                    }
                }
            }
        }
    }

    /// Whether any candidate offset passes `check`.
    func contains(in bytes: UnsafeRawBufferPointer, where check: (Int) -> Bool) -> Bool {
        var found = false
        forEachCandidate(in: bytes) { offset in
            found = check(offset)
            return !found
        }
        return found
    }
}
