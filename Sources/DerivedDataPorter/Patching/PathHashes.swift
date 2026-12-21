import CryptoKit
import Foundation

/// Replacements for the hashes of source paths that Swift Build puts into file names.
///
/// Two source files of one target that have the same name would give two object files of the same
/// name. Swift Build tells them apart by the MD5 of the source file's path, which it appends to
/// the name of everything it derives from such a file: `http-8dbbbfbed36242fff951ff3824f978a9.o`.
/// At a new place that is another name: the file counts as never compiled, and whatever it is
/// linked into is linked again.
///
/// There can be many such files, so they are not searched for one by one. A scan stops at every
/// `-`, and the 32 hex digits that follow, if there are that many, are looked up.
struct PathHashes: Sendable {
    /// A hash as two numbers.
    private struct Key: Hashable, Sendable {
        let high: UInt64
        let low: UInt64
    }

    private var forward: [Key: BytePattern] = [:]
    private var backward: [Key: BytePattern] = [:]

    /// `-` and 32 hex digits.
    private static let length = 33
    private static let dash = UInt8(ascii: "-")

    var isEmpty: Bool { forward.isEmpty }
    var count: Int { forward.count }
    /// One pattern for each hash, for those who search in another way.
    var patterns: [BytePattern] { Array(forward.values) }

    init() {}

    /// - Parameters:
    ///   - nodes: The files a build knows, under the names they had when it ran: llbuild's nodes.
    ///   - newPath: Where such a file is after the move.
    init(nodes: [[UInt8]], newPath: (String) -> String) {
        // What the build appended to the name of an output.
        var wanted: Set<Key> = []
        for node in nodes {
            let nameStart = (node.lastIndex(of: UInt8(ascii: "/")) ?? -1) + 1
            guard node.count - nameStart >= Self.length else { continue }
            node.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                for offset in nameStart...(bytes.count - Self.length) where bytes[offset] == Self.dash {
                    let end = offset + Self.length
                    // A hash ends the name or stands before its extension.
                    guard end == bytes.count || bytes[end] == UInt8(ascii: ".") else { continue }
                    if let key = Self.key(digitsAt: base + offset + 1) { wanted.insert(key) }
                }
            }
        }
        guard !wanted.isEmpty else { return }

        // The paths those are the hashes of.
        for node in nodes where node.first == UInt8(ascii: "/") {
            guard wanted.contains(Self.key(of: Insecure.MD5.hash(data: node))) else { continue }
            let old = String(decoding: node, as: UTF8.self)
            let new = newPath(old)
            guard new != old else { continue }
            let oldSuffix = [Self.dash] + md5Hex(node)
            let newSuffix = [Self.dash] + md5Hex(Array(new.utf8))
            if let key = oldSuffix.withUnsafeBytes({ $0.baseAddress.flatMap { Self.key(digitsAt: $0 + 1) } }) {
                forward[key] = BytePattern(old: oldSuffix, new: newSuffix)
            }
            if let key = newSuffix.withUnsafeBytes({ $0.baseAddress.flatMap { Self.key(digitsAt: $0 + 1) } }) {
                backward[key] = BytePattern(old: newSuffix, new: oldSuffix)
            }
        }
    }

    /// The 32 hex digits at `pointer` as a key, or nil if they are not that.
    private static func key(digitsAt pointer: UnsafeRawPointer) -> Key? {
        var high: UInt64 = 0
        var low: UInt64 = 0
        for index in 0..<32 {
            let byte = pointer.load(fromByteOffset: index, as: UInt8.self)
            let digit: UInt64
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt64(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt64(byte - UInt8(ascii: "a") + 10)
            default: return nil
            }
            if index < 16 {
                high = high << 4 | digit
            } else {
                low = low << 4 | digit
            }
        }
        return Key(high: high, low: low)
    }

    private static func key(of digest: Insecure.MD5.Digest) -> Key {
        var high: UInt64 = 0
        var low: UInt64 = 0
        for (index, byte) in digest.enumerated() {
            if index < 8 {
                high = high << 8 | UInt64(byte)
            } else {
                low = low << 8 | UInt64(byte)
            }
        }
        return Key(high: high, low: low)
    }

    /// Where a hash stands in `bytes` and what replaces it, in the order of the offsets.
    func matches(in bytes: UnsafeRawBufferPointer, reversed: Bool = false) -> [(offset: Int, pattern: BytePattern)] {
        guard !(reversed ? backward : forward).isEmpty, bytes.count >= Self.length, let base = bytes.baseAddress else {
            return []
        }
        var found: [(offset: Int, pattern: BytePattern)] = []
        let last = bytes.count - Self.length
        var position = 0
        while position <= last, let hit = memchr(base + position, Int32(Self.dash), last - position + 1) {
            let offset = base.distance(to: hit)
            if let pattern = pattern(at: offset, in: bytes, reversed: reversed) {
                found.append((offset, pattern))
                position = offset + Self.length
            } else {
                position = offset + 1
            }
        }
        return found
    }

    /// What replaces the hash that begins with the `-` at `offset`, if one does.
    func pattern(at offset: Int, in bytes: UnsafeRawBufferPointer, reversed: Bool = false) -> BytePattern? {
        guard offset + Self.length <= bytes.count, let base = bytes.baseAddress, bytes[offset] == Self.dash,
            let key = Self.key(digitsAt: base + offset + 1)
        else { return nil }
        return (reversed ? backward : forward)[key]
    }

    /// Replaces the hashes in `bytes`; returns how many there were.
    @discardableResult
    func apply(to bytes: inout [UInt8], reversed: Bool = false) -> Int {
        guard !isEmpty else { return 0 }
        let found = bytes.withUnsafeBytes { matches(in: $0, reversed: reversed) }
        for (offset, pattern) in found {
            bytes.replaceSubrange(offset..<offset + pattern.new.count, with: pattern.new)
        }
        return found.count
    }

    /// A file name with its hashes replaced.
    func replacing(inName name: String) -> String {
        guard !isEmpty, name.utf8.count >= Self.length else { return name }
        var bytes = Array(name.utf8)
        return apply(to: &bytes) > 0 ? String(decoding: bytes, as: UTF8.self) : name
    }
}
