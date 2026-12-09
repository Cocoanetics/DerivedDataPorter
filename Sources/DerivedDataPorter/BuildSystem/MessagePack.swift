import Foundation

/// A value of Swift Build's MessagePack dialect, with the byte range it was read from.
struct PackNode {
    enum Value {
        case integer(Int64)
        /// Both `str` and `bin` payloads; Swift Build uses them interchangeably for text.
        case bytes([UInt8])
        case array([PackNode])
        case null
        case other
    }

    let value: Value
    let range: Range<Int>

    var elements: [PackNode] {
        if case .array(let elements) = value { return elements }
        return []
    }

    var bytes: [UInt8]? {
        if case .bytes(let bytes) = value { return bytes }
        return nil
    }

    var isNull: Bool {
        if case .null = value { return true }
        return false
    }

    static func decode(_ data: [UInt8], at start: Int = 0) throws -> PackNode {
        var index = start
        return try decode(data, &index)
    }

    private static func decode(_ data: [UInt8], _ index: inout Int) throws -> PackNode {
        let start = index
        guard index < data.count else { throw PorterError("Task store ends unexpectedly") }
        let tag = data[index]
        index += 1

        func length(_ width: Int) throws -> Int {
            guard index + width <= data.count else { throw PorterError("Task store ends unexpectedly") }
            defer { index += width }
            return data[index..<index + width].reduce(0) { $0 << 8 | Int($1) }
        }
        func payload(_ count: Int) throws -> [UInt8] {
            guard index + count <= data.count else { throw PorterError("Task store ends unexpectedly") }
            defer { index += count }
            return Array(data[index..<index + count])
        }
        func array(_ count: Int) throws -> PackNode {
            var elements: [PackNode] = []
            elements.reserveCapacity(count)
            for _ in 0..<count { elements.append(try decode(data, &index)) }
            return PackNode(value: .array(elements), range: start..<index)
        }

        switch tag {
        case 0x00...0x7f: return PackNode(value: .integer(Int64(tag)), range: start..<index)
        case 0x80...0x8f: return try array(2 * Int(tag & 0x0f))
        case 0x90...0x9f: return try array(Int(tag & 0x0f))
        case 0xa0...0xbf: return PackNode(value: .bytes(try payload(Int(tag & 0x1f))), range: start..<index)
        case 0xc0: return PackNode(value: .null, range: start..<index)
        case 0xc2, 0xc3: return PackNode(value: .integer(tag == 0xc3 ? 1 : 0), range: start..<index)
        case 0xc4, 0xd9: return PackNode(value: .bytes(try payload(try length(1))), range: start..<index)
        case 0xc5, 0xda: return PackNode(value: .bytes(try payload(try length(2))), range: start..<index)
        case 0xc6, 0xdb: return PackNode(value: .bytes(try payload(try length(4))), range: start..<index)
        case 0xca: index += 4; return PackNode(value: .other, range: start..<index)
        case 0xcb: index += 8; return PackNode(value: .other, range: start..<index)
        case 0xcf, 0xd3:
            return PackNode(value: .integer(Int64(truncatingIfNeeded: try length(8))), range: start..<index)
        case 0xdc: return try array(try length(2))
        case 0xdd: return try array(try length(4))
        case 0xde: return try array(2 * (try length(2)))
        case 0xdf: return try array(2 * (try length(4)))
        case 0xe0: return PackNode(value: .integer(Int64(try length(1))), range: start..<index)  // a UInt8
        default: throw PorterError("Unknown task store tag \(String(tag, radix: 16)) at byte \(start)")
        }
    }
}

extension PackNode {
    /// Lets `replace` rewrite the string and binary values of a serialization that contain one of
    /// `needles`, whatever length they have afterwards: each value's own length is written anew.
    /// Arrays and maps count elements, not bytes, so nothing else changes.
    ///
    /// Returns nil if nothing was replaced. Throws for a tag it does not know and for a value that
    /// is no text, which may be a serialization of its own with lengths inside.
    static func replacing(
        in data: [UInt8], finding needles: [[UInt8]], _ replace: (inout [UInt8]) -> Int
    ) throws -> [UInt8]? {
        // Where a needle lies. Only the values around those places are looked at.
        var hits: [Int] = []
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            for needle in needles where !needle.isEmpty {
                var position = 0
                while position + needle.count <= buffer.count,
                    let hit = memmem(base + position, buffer.count - position, needle, needle.count)
                {
                    hits.append(base.distance(to: hit))
                    position = hits[hits.count - 1] + 1
                }
            }
        }
        guard !hits.isEmpty else { return nil }
        hits.sort()

        var result: [UInt8] = []
        var copied = 0
        var index = 0
        var nextHit = 0
        func end(of count: Int) throws -> Int {
            guard index + count <= data.count else { throw PorterError("Serialization ends unexpectedly") }
            return index + count
        }
        func length(_ width: Int) throws -> Int {
            let upperBound = try end(of: width)
            defer { index = upperBound }
            return data[index..<upperBound].reduce(0) { $0 << 8 | Int($1) }
        }
        while index < data.count, nextHit < hits.count {
            let start = index
            let tag = data[index]
            index += 1
            var count: Int?
            switch tag {
            case 0x00...0x9f, 0xc0, 0xc2, 0xc3: break
            case 0xa0...0xbf: count = Int(tag & 0x1f)
            case 0xc4, 0xd9: count = try length(1)
            case 0xc5, 0xda: count = try length(2)
            case 0xc6, 0xdb: count = try length(4)
            case 0xe0: index = try end(of: 1)
            case 0xdc, 0xde: index = try end(of: 2)
            case 0xca, 0xdd, 0xdf: index = try end(of: 4)
            case 0xcb, 0xcf, 0xd3: index = try end(of: 8)
            default: throw PorterError("Unknown tag \(String(tag, radix: 16)) at byte \(start)")
            }
            guard let count else { continue }
            let payload = index..<(try end(of: count))
            index = payload.upperBound
            while nextHit < hits.count, hits[nextHit] < payload.lowerBound { nextHit += 1 }
            guard nextHit < hits.count, hits[nextHit] < payload.upperBound else { continue }
            var value = Array(data[payload])
            guard replace(&value) > 0 else { continue }
            guard value.allSatisfy({ $0 >= 0x20 || $0 == 0x09 || $0 == 0x0a || $0 == 0x0d }) else {
                throw PorterError("A value at byte \(start) is no text")
            }
            let isBinary = [0xc4, 0xc5, 0xc6].contains(tag)
            result += data[copied..<start]
            switch value.count {
            case 0..<32 where !isBinary: result.append(0xa0 | UInt8(value.count))
            case 0..<0x100: result += [isBinary ? 0xc4 : 0xd9, UInt8(value.count)]
            case 0..<0x1_0000: result += [isBinary ? 0xc5 : 0xda, UInt8(value.count >> 8), UInt8(value.count & 0xff)]
            default:
                result.append(isBinary ? 0xc6 : 0xdb)
                result += (0..<4).reversed().map { UInt8(value.count >> ($0 * 8) & 0xff) }
            }
            result += value
            copied = index
        }
        guard copied > 0 else { return nil }
        result += data[copied...]
        return result
    }
}
