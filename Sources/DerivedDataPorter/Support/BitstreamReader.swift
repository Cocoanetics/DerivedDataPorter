import Foundation

/// Walks the records of an LLVM bitstream, the format of Swift modules and precompiled Clang modules.
///
/// A bitstream is blocks inside blocks, each with a number and its length in words of 32 bits, so
/// that a reader can pass over the ones it does not know. A block holds records: a code and numbers,
/// laid out by an abbreviation that the stream itself defines, and maybe a list of numbers or a run
/// of bytes, a blob.
struct BitstreamReader {
    /// What does not follow the format, or goes on past the end.
    struct Malformed: Error {}

    /// A block that was walked through.
    struct Block {
        let id: Int
        /// Its contents, in bytes. The four bytes before them are its length in words.
        var range: Range<Int>
    }

    /// The list of numbers at the end of a record, one after the other from a bit on.
    struct List {
        let start: Int
        let count: Int
        /// How many bits each number takes, or nil if they do not take the same.
        let width: Int?
    }

    struct Blob {
        /// The bit at which the length of the blob is written.
        let lengthBit: Int
        /// The bytes of the blob, which begin and end at a word; what is left of the last is zero.
        let range: Range<Int>
    }

    struct Record {
        let block: Int
        let code: Int
        /// The numbers after the code that stand on their own, all of them in a record without an abbreviation.
        var values: [UInt64] = []
        var list: List?
        var blob: Blob?
    }

    private enum Field {
        case literal(UInt64)
        case fixed(Int)
        case variable(Int)
        case list
        case character
        case blob
    }

    private struct Scope {
        let id: Int
        /// How many bits the number of an abbreviation takes in this block.
        let width: Int
        var abbreviations: [[Field]]
        let index: Int?
    }

    private let bytes: UnsafeRawBufferPointer
    private var bit: Int
    /// The abbreviations that the stream's first block defines for all blocks with a number.
    private var shared: [Int: [[Field]]] = [:]

    /// - Parameter start: Where the blocks begin: after the four bytes that name the format.
    init(_ bytes: UnsafeRawBufferPointer, start: Int) {
        self.bytes = bytes
        bit = start * 8
    }

    /// Passes the records of the blocks with the numbers `entering` to `body`, those of blocks inside
    /// them only if these are named as well, until `body` returns false. Returns the blocks it went
    /// through, each before the ones inside it.
    @discardableResult
    mutating func walk(entering: Set<Int>, _ body: (Record) throws -> Bool) throws -> [Block] {
        let definitions = 0
        var blocks: [Block] = []
        var scopes = [Scope(id: -1, width: 2, abbreviations: [], index: nil)]
        // The block that the definitions are for right now.
        var described: Int?
        while let scope = scopes.last, bit + 32 <= bytes.count * 8 {
            switch try fixed(scope.width) {
            case 0:
                align()
                scopes.removeLast()
                if let index = scope.index, blocks[index].range.upperBound != bit / 8 { throw Malformed() }
            case 1:
                let id = try count(8), width = try count(4)
                align()
                let length = Int(try fixed(32)) * 4, start = bit / 8
                guard start + length <= bytes.count, (1...32).contains(width) else { throw Malformed() }
                if id == definitions || entering.contains(id) {
                    blocks.append(Block(id: id, range: start..<start + length))
                    scopes.append(
                        Scope(id: id, width: width, abbreviations: shared[id] ?? [], index: blocks.count - 1))
                } else {
                    bit = (start + length) * 8
                }
            case 2:
                let fields = try abbreviation()
                if scope.id == definitions {
                    guard let described else { throw Malformed() }
                    shared[described, default: []].append(fields)
                } else {
                    scopes[scopes.count - 1].abbreviations.append(fields)
                }
            case 3:
                let code = try count(6)
                let record = Record(
                    block: scope.id, code: code, values: try (0..<(try count(6))).map { _ in try variable(6) })
                if scope.id == definitions {
                    if code == 1 { described = record.values.first.flatMap { Int(exactly: $0) } }
                } else if try !body(record) {
                    return blocks
                }
            case let number:
                let index = Int(number) - 4
                guard scope.abbreviations.indices.contains(index) else { throw Malformed() }
                let record = try record(of: scope.id, laidOut: scope.abbreviations[index])
                if try !body(record) { return blocks }
            }
        }
        return blocks
    }

    private mutating func abbreviation() throws -> [Field] {
        try (0..<(try count(5))).map { _ in
            if try fixed(1) == 1 { return .literal(try variable(8)) }
            switch try fixed(3) {
            case 1: return .fixed(try width())
            case 2: return .variable(try width())
            case 3: return .list
            case 4: return .character
            case 5: return .blob
            default: throw Malformed()
            }
        }
    }

    private mutating func width() throws -> Int {
        let width = try variable(5)
        guard width <= 64 else { throw Malformed() }
        return Int(width)
    }

    private mutating func record(of block: Int, laidOut fields: [Field]) throws -> Record {
        var numbers: [UInt64] = []
        var list: List?
        var blob: Blob?
        var index = 0
        while index < fields.count {
            switch fields[index] {
            case .list:
                index += 1
                guard index < fields.count else { throw Malformed() }
                let count = try count(6), start = bit
                var width: Int?
                if case .fixed(let bits) = fields[index] {
                    width = bits
                    guard bits * count <= bytes.count * 8 - bit else { throw Malformed() }
                    bit += bits * count
                } else {
                    for _ in 0..<count { _ = try number(fields[index]) }
                }
                list = List(start: start, count: count, width: width)
            case .blob:
                let lengthBit = bit
                let length = try count(6)
                align()
                let start = bit / 8
                guard length <= bytes.count - start else { throw Malformed() }
                blob = Blob(lengthBit: lengthBit, range: start..<start + length)
                bit += length * 8
                align()
            default:
                numbers.append(try number(fields[index]))
            }
            index += 1
        }
        guard let code = numbers.first.flatMap({ Int(exactly: $0) }) else { throw Malformed() }
        return Record(block: block, code: code, values: Array(numbers.dropFirst()), list: list, blob: blob)
    }

    private mutating func number(_ field: Field) throws -> UInt64 {
        switch field {
        case .literal(let value): return value
        case .fixed(let width): return try fixed(width)
        case .variable(let width): return width == 0 ? 0 : try variable(width)
        case .character: return try fixed(6)
        case .list, .blob: throw Malformed()
        }
    }

    private mutating func align() { bit = (bit + 31) & ~31 }

    /// A number that counts bytes, bits or records of the stream: more than it has are not there.
    private mutating func count(_ width: Int) throws -> Int {
        let value = try variable(width)
        guard value <= UInt64(bytes.count) * 8 else { throw Malformed() }
        return Int(value)
    }

    private mutating func fixed(_ width: Int) throws -> UInt64 {
        guard let value = Self.number(at: bit, width: width, in: bytes) else { throw Malformed() }
        bit += width
        return value
    }

    /// A number in pieces of `width` bits, the lowest first; the highest bit of each says whether another follows.
    private mutating func variable(_ width: Int) throws -> UInt64 {
        guard width > 1 else { throw Malformed() }
        let more = UInt64(1) << (width - 1)
        var value: UInt64 = 0
        var shift = 0
        while shift < 64 {
            let piece = try fixed(width)
            value |= (piece & (more - 1)) << shift
            if piece & more == 0 { return value }
            shift += width - 1
        }
        throw Malformed()
    }

    /// The number of up to 64 bits that begins at a bit, or nil past the end.
    static func number(at bit: Int, width: Int, in bytes: UnsafeRawBufferPointer) -> UInt64? {
        guard bit >= 0, width >= 0, width <= 64, bit + width <= bytes.count * 8 else { return nil }
        var value: UInt64 = 0
        var taken = 0
        while taken < width {
            let position = bit + taken, offset = position & 7, count = min(8 - offset, width - taken)
            value |= UInt64((bytes[position >> 3] >> offset) & UInt8((1 << count) - 1)) << taken
            taken += count
        }
        return value
    }
}
