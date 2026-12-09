import CryptoKit
import Foundation

extension Array where Element == UInt8 {
    /// Whether the bytes contain `needle` as a contiguous run.
    func contains(_ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, count >= needle.count else { return false }
        return withUnsafeBytes { haystack in
            needle.withUnsafeBytes { memmem(haystack.baseAddress, haystack.count, $0.baseAddress, $0.count) != nil }
        }
    }

    /// Replaces every occurrence of `old` that `accepts` approves with the equally long `new`;
    /// returns how many were replaced. `accepts` gets the bytes and the offset of an occurrence.
    @discardableResult
    mutating func replaceOccurrences(
        of old: [UInt8], with new: [UInt8], where accepts: (UnsafeRawBufferPointer, Int) -> Bool = { _, _ in true }
    ) -> Int {
        precondition(old.count == new.count, "Replacements must keep the length")
        guard !old.isEmpty, count >= old.count else { return 0 }
        var replaced = 0
        withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var position = 0
            while position <= buffer.count - old.count,
                let hit = memmem(base + position, buffer.count - position, old, old.count)
            {
                let offset = base.distance(to: hit)
                position = offset + new.count
                guard accepts(UnsafeRawBufferPointer(buffer), offset) else { continue }
                buffer[offset..<offset + new.count].copyBytes(from: new)
                replaced += 1
            }
        }
        return replaced
    }

    /// Replaces every occurrence of `old` that `accepts` approves with `new`, which may have
    /// another length; returns how many were replaced. Only for text and for values that carry
    /// their own length somewhere the caller writes anew.
    @discardableResult
    mutating func replaceOccurrences(
        of old: [UInt8], resizingWith new: [UInt8],
        where accepts: (UnsafeRawBufferPointer, Int) -> Bool = { _, _ in true }
    ) -> Int {
        guard !old.isEmpty, count >= old.count else { return 0 }
        var result: [UInt8] = []
        var replaced = 0
        withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var position = 0
            var copied = 0
            while position <= buffer.count - old.count,
                let hit = memmem(base + position, buffer.count - position, old, old.count)
            {
                let offset = base.distance(to: hit)
                position = offset + old.count
                guard accepts(buffer, offset) else { continue }
                if replaced == 0 { result.reserveCapacity(buffer.count + 64) }
                result.append(contentsOf: buffer[copied..<offset])
                result.append(contentsOf: new)
                copied = position
                replaced += 1
            }
            if replaced > 0 { result.append(contentsOf: buffer[copied...]) }
        }
        if replaced > 0 { self = result }
        return replaced
    }

    /// The four bytes at `offset` as a number, the most significant byte first; nil past the end.
    func bigEndian(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return self[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// The four bytes at `offset` as a number, the least significant byte first; nil past the end.
    func littleEndian(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return self[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }
}

/// The lowercase hex spelling of the MD5 digest, as bytes.
func md5Hex(_ bytes: [UInt8]) -> [UInt8] {
    Array(Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined().utf8)
}
