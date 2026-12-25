import Foundation

/// Gives a Swift module the names that the precompiled modules it was built against have at the
/// new place, so that it is byte for byte what the compiler would emit there, without running it.
///
/// A module names them in two kinds of records: in the entries of its explicit module map, by file
/// name, and in the options for Clang (`-fmodule-file=<name>=<path>`). Both are blobs. A new name can
/// be a character shorter or longer, and a blob takes whole words of 32 bits, so what follows can
/// move by some words. Two things in the file depend on that: the length of each block around a
/// blob, and the tables of the index blocks that say at which bit of the file a declaration, a type
/// or a function begins.
///
/// The records are those of Swift's `ModuleFormat.h` and `SILFormat.h`. The numbers in it change
/// from one version of the compiler to the next, and so does the version a module states. A module
/// of another version, or with a record that is not known to hold no such place, is not patched but
/// emitted by the compiler.
struct ModulePatch {
    /// The versions of the format these records are known for: that of Swift 6.4.
    static let knownVersions: Set<[UInt64]> = [[0, 1003]]

    private enum BlockID {
        static let module = 8, control = 9, input = 10, index = 13, silIndex = 15, options = 16
        static let all: Set<Int> = [module, control, input, index, silIndex, options]
    }

    /// A blob that names precompiled modules.
    private struct Site {
        let blob: BitstreamReader.Blob
        /// Whether it is an entry of the module map, or an option for Clang otherwise.
        let isMapEntry: Bool
    }

    private let old: [UInt8]
    private var sites: [Site] = []
    private var blocks: [BitstreamReader.Block] = []
    /// Lists of places in the file, each a number of bits from its start.
    private var places: [BitstreamReader.List] = []
    /// The bits of the file at which a hash table holds such a place, in 32 bits.
    private var tablePlaces: [Int] = []

    /// Nil for a module that cannot be patched.
    init?(_ module: [UInt8]) {
        old = module
        guard module.starts(with: [0xe2, 0x9c, 0xa8, 0x0e]) else { return nil }
        do {
            var isKnownVersion = false
            var sites: [Site] = [], places: [BitstreamReader.List] = [], tablePlaces: [Int] = []
            let blocks = try module.withUnsafeBytes { bytes in
                var reader = BitstreamReader(bytes, start: 4)
                return try reader.walk(entering: BlockID.all) { record in
                    switch (record.block, record.code) {
                    case (BlockID.control, 1):
                        isKnownVersion = Self.knownVersions.contains(Array(record.values.prefix(2)))
                    case (BlockID.input, 11), (BlockID.options, 2):
                        guard let blob = record.blob else { throw BitstreamReader.Malformed() }
                        sites.append(Site(blob: blob, isMapEntry: record.block == BlockID.input))
                    case (BlockID.index, _), (BlockID.silIndex, _):
                        switch Self.contents(of: record) {
                        case .places(let list): places.append(list)
                        case .tableOfPlaces(let blob, let start):
                            tablePlaces += try Self.places(inTableAt: start, of: bytes, blob: blob.range)
                        case .noPlaces: break
                        case .unknown: throw BitstreamReader.Malformed()
                        }
                    default:
                        // No other record is known to name a precompiled module.
                        if let blob = record.blob, bytes[blob.range].contains(".pcm") {
                            throw BitstreamReader.Malformed()
                        }
                    }
                    return true
                }
            }
            guard isKnownVersion else { return nil }
            (self.sites, self.places, self.tablePlaces, self.blocks) = (sites, places, tablePlaces, blocks)
        } catch {
            return nil
        }
    }

    private enum IndexContents {
        /// Places in the file.
        case places(BitstreamReader.List)
        /// A hash table from names to places in the file, which begins at a byte of the blob.
        case tableOfPlaces(BitstreamReader.Blob, start: Int)
        /// Numbers of declarations and such, and places within a blob.
        case noPlaces
        case unknown
    }

    private static func contents(of record: BitstreamReader.Record) -> IndexContents {
        let holdsPlaces: Bool
        if record.block == BlockID.index {
            switch record.code {
            // Types, declarations, local contexts, generic signatures and environments, conformances
            // of three kinds, SIL layouts, substitution maps, Clang types.
            case 1, 2, 12, 15...20, 26, 27: holdsPlaces = true
            // The members of types by name.
            case 23:
                guard let blob = record.blob, let start = record.values.first.flatMap({ Int(exactly: $0) })
                else { return .unknown }
                return .tableOfPlaces(blob, start: start)
            case 3...11, 13, 14, 21, 22, 24, 25, 28: holdsPlaces = false
            default: return .unknown
            }
        } else {
            switch record.code {
            // Functions, tables of classes, of deinitializers, global variables, witness tables of two
            // kinds, override tables, properties, differentiability witnesses; before each its names.
            case 2, 4, 6, 8, 10, 12, 14, 15, 17: holdsPlaces = true
            case 1, 3, 5, 7, 9, 11, 13, 16, 18: holdsPlaces = false
            default: return .unknown
            }
        }
        guard holdsPlaces else { return .noPlaces }
        guard let list = record.list, list.width.map({ (1...64).contains($0) }) == true else { return .unknown }
        return .places(list)
    }

    /// Where the values of a hash table are, which are places in the file.
    ///
    /// LLVM's on-disk hash table is the number of buckets and of entries, and for each bucket where
    /// in the blob it begins, or 0. A bucket is the number of its entries in 16 bits, and each of
    /// them the hash in 32 bits, the length of the key in 16, the key and the value.
    private static func places(
        inTableAt start: Int, of bytes: UnsafeRawBufferPointer, blob: Range<Int>
    ) throws -> [Int] {
        func number(at offset: Int, bytes count: Int) throws -> Int {
            guard offset >= 0, offset <= blob.count - count,
                let value = BitstreamReader.number(at: (blob.lowerBound + offset) * 8, width: count * 8, in: bytes)
            else { throw BitstreamReader.Malformed() }
            return Int(value)
        }
        let buckets = try number(at: start, bytes: 4), entries = try number(at: start + 4, bytes: 4)
        guard buckets <= blob.count / 4 else { throw BitstreamReader.Malformed() }
        var result: [Int] = []
        for bucket in 0..<buckets {
            var position = try number(at: start + 8 + 4 * bucket, bytes: 4)
            guard position != 0 else { continue }
            let count = try number(at: position, bytes: 2)
            position += 2
            for _ in 0..<count {
                position += 6 + (try number(at: position + 4, bytes: 2))
                _ = try number(at: position, bytes: 4)
                result.append((blob.lowerBound + position) * 8)
                position += 4
            }
        }
        guard result.count == entries else { throw BitstreamReader.Malformed() }
        return result
    }
}

// MARK: - Writing

extension ModulePatch {
    /// The module with each path of `paths` in place of the old one, or nil if it names a
    /// precompiled module that they do not have or that is ambiguous.
    func module(naming paths: [(old: String, new: String)]) -> [UInt8]? {
        let names = Names(paths)
        var result: [UInt8] = []
        result.reserveCapacity(old.count + 4 * sites.count)
        // After which byte of the old module everything has moved, and by how many bytes in all.
        var moves: [(from: Int, by: Int)] = []
        var copied = 0
        for site in sites {
            guard let contents = names.replacing(in: old[site.blob.range], isMapEntry: site.isMapEntry) else {
                return nil
            }
            guard !old[site.blob.range].elementsEqual(contents) else { continue }
            // The length stands before the blob, which begins at the next word.
            let word = site.blob.lengthBit / 32 * 4
            result += old[copied..<word]
            result += Self.length(contents.count, after: site.blob.lengthBit % 32, of: old[word..<word + 4])
            result += contents
            result += [UInt8](repeating: 0, count: -contents.count & 3)
            copied = (site.blob.range.upperBound + 3) & ~3
            moves.append((copied, result.count - copied))
        }
        result += old[copied...]
        guard moves.contains(where: { $0.by != 0 }) else { return result }

        func shift(at byte: Int) -> Int { moves.last { $0.from <= byte }?.by ?? 0 }
        for block in blocks {
            let end = block.range.upperBound, start = block.range.lowerBound
            let grown = shift(at: end) - shift(at: start)
            guard grown != 0 else { continue }
            let length = (block.range.count + grown) / 4
            guard Self.write(length, at: (start - 4 + shift(at: start)) * 8, width: 32, to: &result) else { return nil }
        }
        for list in places {
            guard let width = list.width else { return nil }
            let moved = shift(at: list.start / 8) * 8
            for index in 0..<list.count
            where !move(at: list.start + index * width, movedBy: moved, width: width, shift: shift, in: &result) {
                return nil
            }
        }
        for place in tablePlaces
        where !move(at: place, movedBy: shift(at: place / 8) * 8, width: 32, shift: shift, in: &result) {
            return nil
        }
        return result
    }

    /// Corrects the place in the file that is written at a bit of the old module.
    private func move(
        at bit: Int, movedBy distance: Int, width: Int, shift: (Int) -> Int, in result: inout [UInt8]
    ) -> Bool {
        guard let place = old.withUnsafeBytes({ BitstreamReader.number(at: bit, width: width, in: $0) }),
            place <= UInt64(old.count) * 8
        else { return false }
        let distanceOfPlace = shift(Int(place) / 8) * 8
        return distanceOfPlace == 0
            || Self.write(Int(place) + distanceOfPlace, at: bit + distance, width: width, to: &result)
    }

    /// The bits of `word` before `bit`, then the length of a blob, filled up to a word.
    private static func length(_ length: Int, after bit: Int, of word: ArraySlice<UInt8>) -> [UInt8] {
        // Six bits at a time, the lowest first; the highest of the six says that more follow.
        var pieces: [UInt64] = []
        var rest = UInt64(length)
        repeat {
            pieces.append(rest & 0x1f | (rest > 0x1f ? 0x20 : 0))
            rest >>= 5
        } while rest > 0
        var result = Array(word) + [0, 0, 0, 0, 0, 0, 0, 0]
        let end = bit + 6 * pieces.count
        for position in bit..<result.count * 8 { result[position / 8] &= ~(1 << (position % 8)) }
        for (index, piece) in pieces.enumerated() { _ = write(Int(piece), at: bit + 6 * index, width: 6, to: &result) }
        return Array(result[..<((end + 31) / 32 * 4)])
    }

    private static func write(_ value: Int, at bit: Int, width: Int, to bytes: inout [UInt8]) -> Bool {
        guard value >= 0, width >= 63 || value >> width == 0, bit + width <= bytes.count * 8 else { return false }
        var written = 0
        while written < width {
            let position = bit + written, offset = position & 7, count = min(8 - offset, width - written)
            let mask = UInt8((1 << count) - 1)
            bytes[position >> 3] &= ~(mask << offset)
            bytes[position >> 3] |= (UInt8(truncatingIfNeeded: value >> written) & mask) << offset
            written += count
        }
        return true
    }

    /// The new names of precompiled modules.
    private struct Names {
        private var paths: [[UInt8]: [UInt8]] = [:]
        /// By file name alone; empty where two files with one old name got different new ones.
        private var files: [[UInt8]: [UInt8]] = [:]

        init(_ pairs: [(old: String, new: String)]) {
            for (old, new) in pairs {
                paths[Array(old.utf8)] = Array(new.utf8)
                let oldFile = Self.file(old), newFile = Self.file(new)
                files[oldFile] = files[oldFile].map { $0 == newFile ? newFile : [] } ?? newFile
            }
        }

        private static func file(_ path: String) -> [UInt8] { Array((path as NSString).lastPathComponent.utf8) }

        /// A blob with the new names in it, or nil if it has one that is not known.
        func replacing(in blob: ArraySlice<UInt8>, isMapEntry: Bool) -> [UInt8]? {
            let compiled = Array(".pcm".utf8)
            guard blob.contains(compiled) else { return Array(blob) }
            guard isMapEntry else {
                // `-fmodule-file=<name>=<path>`; a path may hold "=" as well.
                let option = Array("-fmodule-file=".utf8)
                guard blob.starts(with: option),
                    let equals = blob.dropFirst(option.count).firstIndex(of: UInt8(ascii: "=")),
                    let path = paths[Array(blob[(equals + 1)...])]
                else { return nil }
                return blob[...equals] + path
            }
            // The module's name, its file and others, each ended by a zero.
            var fields: [[UInt8]] = []
            for field in blob.split(separator: 0, omittingEmptySubsequences: false) {
                guard field.suffix(compiled.count).elementsEqual(compiled) else {
                    fields.append(Array(field))
                    continue
                }
                guard let file = files[Array(field)], !file.isEmpty else { return nil }
                fields.append(file)
            }
            return Array(fields.joined(separator: [0]))
        }
    }
}

extension Collection where Element == UInt8 {
    /// Whether the characters of a text occur in a row.
    fileprivate func contains(_ text: String) -> Bool { contains(Array(text.utf8)) }

    fileprivate func contains(_ other: [UInt8]) -> Bool {
        var rest = self[...]
        while let start = other.first.flatMap({ rest.firstIndex(of: $0) }) {
            if rest[start...].starts(with: other) { return true }
            rest = rest[rest.index(after: start)...]
        }
        return false
    }
}
