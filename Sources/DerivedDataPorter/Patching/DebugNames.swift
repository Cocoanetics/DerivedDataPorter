import Foundation

/// Brings the name tables of a Mach-O file's debug info back in line with its names.
///
/// Beside the debug info of an object file a compiler writes hash tables of the names in it, and
/// `dsymutil` writes them into a dSYM bundle: a debugger finds a name in them without reading
/// the debug info. DWARF 5 has one table, `__debug_names`; before it there were four,
/// `__apple_names`, `__apple_types`, `__apple_namespac` and `__apple_objc`. An entry lies under
/// the hash of its name. C++ names a lambda after the place it is written at, as in
/// `Cleanup<(lambda at /checkout/Sources/file.cc:25:37)>`, so a name can hold a path, and with a
/// new path it belongs under another hash, at another place of the table. A table is as large
/// wherever its entries lie, so it is laid out again in place. The object files inside a static
/// library and the slices of a universal file are treated like a file of their own.
///
/// A table is written only if laying it out for the names as they were gives the table as it is
/// in the file.
enum DebugNames {
    struct Outcome {
        /// Tables that were laid out again.
        var rewritten = 0
        /// Tables that are not laid out as expected. They stay as they are: if a name in one of
        /// them changed, a debugger does not find it there by its name.
        var unexplained = 0
    }

    /// Lays out again the name tables of the file behind `descriptor` in which a name changed.
    ///
    /// `replaced` is what was just replaced in the file, sorted by offset: each pattern's `new`
    /// bytes are in the file now, and its `old` bytes were there before.
    static func rehash(descriptor: Int32, replaced: [(offset: Int, pattern: BytePattern)]) -> Outcome {
        var outcome = Outcome()
        for image in MachOFile.images(descriptor: descriptor) {
            let sections = MachOFile.sections(descriptor: descriptor, image: image, segment: "__DWARF")
            let tables = sections.filter { $0.name.hasPrefix("__apple_") || $0.name == "__debug_names" }
            guard !tables.isEmpty, let strings = sections.first(where: { $0.name == "__debug_str" }) else { continue }
            // A static library has an image per object file, so the replacements are not gone through for each.
            func firstReplacement(from offset: Int) -> Int {
                var low = 0
                var high = replaced.count
                while low < high {
                    let middle = (low + high) / 2
                    if replaced[middle].offset < offset { low = middle + 1 } else { high = middle }
                }
                return low
            }
            let changes = replaced[
                firstReplacement(from: strings.range.lowerBound)..<firstReplacement(from: strings.range.upperBound)]
            guard !changes.isEmpty, let pool = MachOFile.read(strings.range, from: descriptor) else { continue }
            let names = Names(
                pool: pool, changes: changes.map { ($0.offset - strings.range.lowerBound, $0.pattern.old) })

            for section in tables {
                guard let bytes = MachOFile.read(section.range, from: descriptor) else { continue }
                let renewal =
                    section.name == "__debug_names"
                    ? NameIndex.renewal(of: bytes, names: names) : AppleTable.renewal(of: bytes, names: names)
                switch renewal {
                case .unchanged:
                    continue
                case .renewed(let renewed)
                where section.relocationCount == 0 && renewed.count == bytes.count
                    && pwrite(descriptor, renewed, renewed.count, off_t(section.range.lowerBound)) == renewed.count:
                    outcome.rewritten += 1
                default:
                    outcome.unexplained += 1
                }
            }
        }
        return outcome
    }

    /// The hash that the tables are keyed by, of Daniel J. Bernstein.
    static func hash(_ name: some Sequence<UInt8>) -> UInt32 {
        name.reduce(5381) { $0 &* 33 &+ UInt32($1) }
    }

    private enum Renewal {
        /// No name of the table changed.
        case unchanged
        /// The table for the names as they are now.
        case renewed([UInt8])
        /// The table is not laid out as expected.
        case unexplained
    }

    /// The strings of the debug info, as they are and as they were before the replacements.
    private struct Names {
        let pool: [UInt8]
        /// The strings a replacement was made in, by where they begin, as they were before.
        private var before: [Int: [UInt8]] = [:]

        init(pool: [UInt8], changes: [(position: Int, old: [UInt8])]) {
            self.pool = pool
            for (position, bytes) in changes {
                let start = pool.startOfString(at: position)
                var old = before[start] ?? pool.string(at: start)
                guard position - start + bytes.count <= old.count else { continue }
                old.replaceSubrange((position - start)..<(position - start + bytes.count), with: bytes)
                before[start] = old
            }
        }

        /// Whether the name that begins at `offset` was another one before.
        func isChanged(at offset: Int) -> Bool {
            guard offset >= 0, offset < pool.count, before[pool.startOfString(at: offset)] != nil else { return false }
            return self[offset].map { $0.now != $0.before } ?? false
        }

        /// The name that begins at `offset` as it is now and as it was. A name may begin inside
        /// a string.
        subscript(offset: Int) -> (now: [UInt8], before: [UInt8])? {
            guard offset >= 0, offset < pool.count else { return nil }
            let now = pool.string(at: offset)
            let start = pool.startOfString(at: offset)
            guard let old = before[start], offset - start <= old.count else { return (now, now) }
            return (now, Array(old[(offset - start)...]))
        }
    }
}

// MARK: - The four tables before DWARF 5

extension DebugNames {
    /// One of the four older tables.
    ///
    /// After a header come the buckets, each the index of its first hash, then the hashes, then
    /// for each hash the place of its entries, then the entries. A hash belongs to the bucket of
    /// its remainder by the number of buckets; the hashes are sorted by bucket and by value, and
    /// the entries lie in the order of their hashes. Names with the same hash share it.
    private struct AppleTable {
        struct Block {
            var hash: UInt32
            let names: [Name]
            /// The entries of the hash with the zero that ends them.
            let bytes: Range<Int>
        }

        struct Name {
            /// Where the name begins among the strings of the debug info.
            let string: Int
            /// Its entries, each as wide as the header says.
            let entries: Range<Int>
        }

        let bytes: [UInt8]
        let bucketCount: Int
        /// Where the buckets begin, after the header.
        let bucketsStart: Int
        let entryWidth: Int
        /// Where an entry holds the hash of the name with the names of all that encloses it
        /// before it. `dsymutil` writes it for types.
        private(set) var qualifiedHash: Int?
        private(set) var blocks: [Block] = []

        private static let magic: UInt32 = 0x4841_5348
        /// How many bytes each kind of value of an entry takes: DW_FORM_data1, 2, 4 and 8.
        private static let widths: [UInt32: Int] = [0x0b: 1, 0x05: 2, 0x06: 4, 0x07: 8]
        /// DW_ATOM_qual_name_hash in DW_FORM_data4.
        private static let qualifiedHashAtom: UInt32 = 0x0006_0006

        init?(_ bytes: [UInt8]) {
            // Version 1 and hash function 0, two bytes each.
            guard bytes.littleEndian(at: 0) == Self.magic, bytes.littleEndian(at: 4) == 1,
                let bucketCount = bytes.littleEndian(at: 8), let hashCount = bytes.littleEndian(at: 12),
                let headerDataLength = bytes.littleEndian(at: 16), let atomCount = bytes.littleEndian(at: 24),
                bucketCount >= 1, bucketCount <= bytes.count / 4, hashCount <= bytes.count / 8,
                atomCount <= 16, headerDataLength == 8 + 4 * atomCount
            else { return nil }
            var entryWidth = 0
            for atom in 0..<Int(atomCount) {
                guard let typeAndForm = bytes.littleEndian(at: 28 + 4 * atom),
                    let width = Self.widths[typeAndForm >> 16]
                else { return nil }
                if typeAndForm == Self.qualifiedHashAtom { qualifiedHash = entryWidth }
                entryWidth += width
            }
            self.bytes = bytes
            self.bucketCount = Int(bucketCount)
            self.entryWidth = entryWidth
            bucketsStart = 20 + Int(headerDataLength)
            let hashesStart = bucketsStart + 4 * self.bucketCount
            let offsetsStart = hashesStart + 4 * Int(hashCount)
            for index in 0..<Int(hashCount) {
                guard let hash = bytes.littleEndian(at: hashesStart + 4 * index),
                    let start = bytes.littleEndian(at: offsetsStart + 4 * index)
                else { return nil }
                var position = Int(start)
                var names: [Name] = []
                while true {
                    guard let string = bytes.littleEndian(at: position) else { return nil }
                    position += 4
                    if string == 0 { break }
                    guard let entryCount = bytes.littleEndian(at: position), Int(entryCount) <= bytes.count else {
                        return nil
                    }
                    let entries = (position + 4)..<(position + 4 + Int(entryCount) * entryWidth)
                    names.append(Name(string: Int(string), entries: entries))
                    position = entries.upperBound
                }
                blocks.append(Block(hash: hash, names: names, bytes: Int(start)..<position))
            }
        }

        static func renewal(of bytes: [UInt8], names: Names) -> Renewal {
            guard let table = AppleTable(bytes) else { return .unexplained }
            guard table.blocks.contains(where: { $0.names.contains { names.isChanged(at: $0.string) } }) else {
                return .unchanged
            }
            var renewed = table.blocks
            var entries = bytes
            var hashes: Set<UInt32> = []
            for (index, block) in table.blocks.enumerated() {
                var hash: UInt32?
                for name in block.names {
                    guard let spellings = names[name.string], DebugNames.hash(spellings.before) == block.hash else {
                        return .unexplained
                    }
                    let now = DebugNames.hash(spellings.now)
                    // Names that shared a hash and no longer do would need a table of another size.
                    guard hash == nil || hash == now else { return .unexplained }
                    hash = now
                    // The hash of a string changes by the same amount whatever stands before it.
                    guard let qualifiedHash = table.qualifiedHash, now != block.hash else { continue }
                    for entry in stride(
                        from: name.entries.lowerBound, to: name.entries.upperBound, by: table.entryWidth)
                    {
                        guard let old = bytes.littleEndian(at: entry + qualifiedHash) else { return .unexplained }
                        entries.replace(littleEndian: old &+ now &- block.hash, at: entry + qualifiedHash)
                    }
                }
                renewed[index].hash = hash ?? block.hash
                // So would two hashes that have become one.
                guard hashes.insert(renewed[index].hash).inserted else { return .unexplained }
            }
            guard table.layout(of: table.blocks, entries: bytes) == bytes else { return .unexplained }
            return .renewed(table.layout(of: renewed, entries: entries))
        }

        /// The table with the hashes of `blocks` and their entries as they are in `entries`.
        private func layout(of blocks: [Block], entries: [UInt8]) -> [UInt8] {
            let count = UInt32(bucketCount)
            let ordered = blocks.sorted { ($0.hash % count, $0.hash) < ($1.hash % count, $1.hash) }
            var buckets = [UInt32](repeating: .max, count: bucketCount)
            for (index, block) in ordered.enumerated().reversed() { buckets[Int(block.hash % count)] = UInt32(index) }
            var position = bucketsStart + 4 * bucketCount + 8 * ordered.count
            var offsets: [UInt32] = []
            for block in ordered {
                offsets.append(UInt32(truncatingIfNeeded: position))
                position += block.bytes.count
            }
            var result = Array(bytes[..<bucketsStart])
            result.reserveCapacity(bytes.count)
            result.append(littleEndian: buckets + ordered.map(\.hash) + offsets)
            for block in ordered { result += entries[block.bytes] }
            return result
        }
    }
}

// MARK: - The table of DWARF 5

extension DebugNames {
    /// One unit of the name table of DWARF 5; a section holds one or more.
    ///
    /// After a header and the lists of the units it covers come the buckets, each the number of
    /// its first name, counted from one. Then every name has its hash, its string and the place
    /// of its entries, in three lists. The kinds of entries follow, then the entries. The names
    /// are sorted like the hashes of the older tables, but every name has a hash of its own, and
    /// upper and lower case hash alike. The kinds of entries are numbered in the order in which
    /// the entries use them. An entry can name the entry of the name that encloses it by its
    /// place among the entries. Both change when entries move.
    private struct NameIndex {
        struct Name {
            var hash: UInt32
            /// Where the name begins among the strings of the debug info.
            let string: Int
            /// Its entries with the zero that ends them, counted from where the entries begin.
            let entries: Range<Int>
            /// Where each of its entries begins, with the number of its kind. Counted likewise.
            let kinds: [Int]
            /// Where its entries hold the place of another entry, counted likewise.
            let parents: [Int]
        }

        /// A kind of entry: what its values say and in which form they are written.
        struct Kind {
            let values: [(attribute: UInt64, form: UInt64)]
            /// Its description without its number.
            let description: Range<Int>
        }

        let bytes: [UInt8]
        let bucketCount: Int
        /// Where the buckets begin, after the header and the lists of units.
        let bucketsStart: Int
        /// The descriptions of the kinds of entries. The entries begin where they end.
        let abbreviations: Range<Int>
        /// What follows the last description.
        let abbreviationsEnd: Range<Int>
        private(set) var kinds: [UInt8: Kind] = [:]
        private(set) var names: [Name] = []

        /// DW_IDX_parent in DW_FORM_ref4: the place of the enclosing name's entry.
        private static let parent: UInt64 = 4
        private static let reference4: UInt64 = 0x13

        init?(_ bytes: [UInt8]) {
            // The length of what follows, then version 5 and two bytes that are zero.
            guard let length = bytes.littleEndian(at: 0), Int(length) + 4 == bytes.count,
                bytes.littleEndian(at: 4) == 5,
                let unitCount = bytes.littleEndian(at: 8), let localTypeUnitCount = bytes.littleEndian(at: 12),
                let foreignTypeUnitCount = bytes.littleEndian(at: 16), let bucketCount = bytes.littleEndian(at: 20),
                let nameCount = bytes.littleEndian(at: 24), let abbreviationsSize = bytes.littleEndian(at: 28),
                let augmentationSize = bytes.littleEndian(at: 32), bucketCount >= 1
            else { return nil }
            let sizes = [
                unitCount, localTypeUnitCount, foreignTypeUnitCount, bucketCount, nameCount, abbreviationsSize,
                augmentationSize,
            ]
            guard sizes.allSatisfy({ Int($0) <= bytes.count }) else { return nil }
            self.bytes = bytes
            self.bucketCount = Int(bucketCount)
            bucketsStart =
                36 + Int(augmentationSize) + 4 * Int(unitCount) + 4 * Int(localTypeUnitCount)
                + 8 * Int(foreignTypeUnitCount)
            let hashesStart = bucketsStart + 4 * self.bucketCount
            let stringsStart = hashesStart + 4 * Int(nameCount)
            let offsetsStart = stringsStart + 4 * Int(nameCount)
            let abbreviationsStart = offsetsStart + 4 * Int(nameCount)
            abbreviations = abbreviationsStart..<(abbreviationsStart + Int(abbreviationsSize))
            guard abbreviations.upperBound <= bytes.count else { return nil }

            // A description: the number of the kind, a tag, then pairs of what a value says and
            // its form, ended by two zeros. A zero for a number ends the descriptions.
            var position = abbreviations.lowerBound
            let end = abbreviations.upperBound
            var lastDescription = end
            while position < end {
                let start = position
                guard let number = bytes.unsignedLEB(at: &position, before: end) else { return nil }
                if number == 0 {
                    lastDescription = start
                    break
                }
                // A number above 127 takes more than one byte, and then an entry of another kind
                // is not as long.
                guard number < 0x80, kinds[UInt8(number)] == nil else { return nil }
                let description = position
                guard bytes.unsignedLEB(at: &position, before: end) != nil else { return nil }
                var values: [(attribute: UInt64, form: UInt64)] = []
                while true {
                    guard let attribute = bytes.unsignedLEB(at: &position, before: end),
                        let form = bytes.unsignedLEB(at: &position, before: end)
                    else { return nil }
                    if attribute == 0, form == 0 { break }
                    values.append((attribute, form))
                }
                kinds[UInt8(number)] = Kind(values: values, description: description..<position)
            }
            abbreviationsEnd = lastDescription..<end

            let entriesStart = end
            for index in 0..<Int(nameCount) {
                guard let hash = bytes.littleEndian(at: hashesStart + 4 * index),
                    let string = bytes.littleEndian(at: stringsStart + 4 * index),
                    let offset = bytes.littleEndian(at: offsetsStart + 4 * index)
                else { return nil }
                var position = entriesStart + Int(offset)
                var starts: [Int] = []
                var parents: [Int] = []
                while true {
                    let start = position
                    guard let number = bytes.unsignedLEB(at: &position, before: bytes.count) else { return nil }
                    if number == 0 { break }
                    guard number < 0x80, let kind = kinds[UInt8(number)] else { return nil }
                    starts.append(start - entriesStart)
                    for (attribute, form) in kind.values {
                        if attribute == Self.parent, form == Self.reference4 { parents.append(position - entriesStart) }
                        guard let width = Self.width(ofForm: form, in: bytes, at: position) else { return nil }
                        position += width
                    }
                }
                names.append(
                    Name(
                        hash: hash, string: Int(string), entries: Int(offset)..<(position - entriesStart),
                        kinds: starts, parents: parents))
            }
        }

        /// How many bytes the value of a form takes at `position`.
        private static func width(ofForm form: UInt64, in bytes: [UInt8], at position: Int) -> Int? {
            switch form {
            case 0x19: return 0  // DW_FORM_flag_present
            case 0x0b, 0x0c, 0x11: return 1  // data1, flag, ref1
            case 0x05, 0x12: return 2  // data2, ref2
            case 0x06, 0x13: return 4  // data4, ref4
            case 0x07, 0x14, 0x20: return 8  // data8, ref8, ref_sig8
            case 0x0f, 0x15:  // udata, ref_udata
                var end = position
                return bytes.unsignedLEB(at: &end, before: bytes.count) == nil ? nil : end - position
            default: return nil
            }
        }

        /// The hash of a name without regard to case. Only for names in ASCII: the others are
        /// folded by rules of Unicode that are not rebuilt here.
        private static func hash(_ name: [UInt8]) -> UInt32? {
            guard name.allSatisfy({ $0 < 0x80 }) else { return nil }
            return DebugNames.hash(name.lazy.map { (0x41...0x5a).contains($0) ? $0 + 0x20 : $0 })
        }

        static func renewal(of bytes: [UInt8], names: Names) -> Renewal {
            var result = bytes
            var changed = false
            var start = 0
            while start < bytes.count {
                guard let length = bytes.littleEndian(at: start), length != .max,
                    start + 4 + Int(length) <= bytes.count,
                    let unit = NameIndex(Array(bytes[start..<(start + 4 + Int(length))]))
                else { return .unexplained }
                switch unit.renewal(names: names) {
                case .unchanged:
                    break
                case .renewed(let renewed) where renewed.count == unit.bytes.count:
                    result.replaceSubrange(start..<(start + renewed.count), with: renewed)
                    changed = true
                default:
                    return .unexplained
                }
                start += 4 + Int(length)
            }
            return changed ? .renewed(result) : .unchanged
        }

        private func renewal(names strings: Names) -> Renewal {
            var renewed = names
            var changed: [Int] = []
            for (index, name) in names.enumerated() where strings.isChanged(at: name.string) {
                guard let spellings = strings[name.string], Self.hash(spellings.before) == name.hash,
                    let hash = Self.hash(spellings.now)
                else { return .unexplained }
                renewed[index].hash = hash
                changed.append(index)
            }
            guard !changed.isEmpty else { return .unchanged }
            // The number of buckets follows from the number of different hashes, and names with
            // the same hash lie in the order the compiler met them, which the table does not
            // tell. So the names that share a changed name's hash now have to be the ones that
            // shared it before: then there are as many hashes as there were, and those names
            // lie as they lay. Names share a hash when only upper and lower case tell them
            // apart, as with a type `Cleanup<…>` and the function `cleanup<…>` that makes one.
            let old = Dictionary(grouping: names.indices) { names[$0].hash }
            let new = Dictionary(grouping: renewed.indices) { renewed[$0].hash }
            guard changed.allSatisfy({ old[names[$0].hash] == new[renewed[$0].hash] }),
                layout(of: names) == bytes, let result = layout(of: renewed)
            else { return .unexplained }
            return .renewed(result)
        }

        private func layout(of names: [Name]) -> [UInt8]? {
            let count = UInt32(bucketCount)
            // Names with the same hash stay in the order they have.
            let order = names.indices.sorted {
                (names[$0].hash % count, names[$0].hash, $0) < (names[$1].hash % count, names[$1].hash, $1)
            }
            let entriesStart = abbreviations.upperBound
            var buckets = [UInt32](repeating: 0, count: bucketCount)
            /// Where the entries of each name begin from now on.
            var starts = [Int](repeating: 0, count: names.count)
            var size = 0
            /// The kinds of entries in the order of their use, and the number each gets by it.
            var used: [UInt8] = []
            var numbers: [UInt8: UInt8] = [:]
            for (place, index) in order.enumerated() {
                let bucket = Int(names[index].hash % count)
                if buckets[bucket] == 0 { buckets[bucket] = UInt32(place + 1) }
                starts[index] = size
                size += names[index].entries.count
                for start in names[index].kinds where numbers[bytes[entriesStart + start]] == nil {
                    used.append(bytes[entriesStart + start])
                    numbers[bytes[entriesStart + start]] = UInt8(used.count)
                }
            }
            guard entriesStart + size <= bytes.count, used.count == kinds.count else { return nil }

            let byPlace = names.indices.sorted { names[$0].entries.lowerBound < names[$1].entries.lowerBound }
            /// Where the entry that was at `place` is from now on.
            func moved(_ place: Int) -> Int? {
                var low = 0
                var high = byPlace.count
                while low < high {
                    let middle = (low + high) / 2
                    if names[byPlace[middle]].entries.lowerBound <= place { low = middle + 1 } else { high = middle }
                }
                guard low > 0, names[byPlace[low - 1]].entries.contains(place) else { return nil }
                return starts[byPlace[low - 1]] + place - names[byPlace[low - 1]].entries.lowerBound
            }

            var result = Array(bytes[..<bucketsStart])
            result.reserveCapacity(bytes.count)
            result.append(littleEndian: buckets)
            result.append(littleEndian: order.map { names[$0].hash })
            result.append(littleEndian: order.map { UInt32(truncatingIfNeeded: names[$0].string) })
            result.append(littleEndian: order.map { UInt32(truncatingIfNeeded: starts[$0]) })
            for (number, kind) in used.enumerated() {
                guard let description = kinds[kind]?.description else { return nil }
                result.append(UInt8(number + 1))
                result += bytes[description]
            }
            result += bytes[abbreviationsEnd]
            for index in order {
                let name = names[index]
                let start = result.count - name.entries.lowerBound
                result += bytes[(entriesStart + name.entries.lowerBound)..<(entriesStart + name.entries.upperBound)]
                for kind in name.kinds {
                    guard let number = numbers[bytes[entriesStart + kind]] else { return nil }
                    result[start + kind] = number
                }
                for parent in name.parents {
                    guard let old = bytes.littleEndian(at: entriesStart + parent), let new = moved(Int(old)) else {
                        return nil
                    }
                    result.replace(littleEndian: UInt32(truncatingIfNeeded: new), at: start + parent)
                }
            }
            // What follows the entries fills the unit up to a multiple of four bytes.
            result += bytes[(entriesStart + size)...]
            return result
        }
    }
}

extension Array where Element == UInt8 {
    /// Where the zero-terminated string begins that the byte at `offset` belongs to.
    fileprivate func startOfString(at offset: Int) -> Int {
        var start = offset
        while start > 0, self[start - 1] != 0 { start -= 1 }
        return start
    }

    /// The zero-terminated string that begins at `offset`, without the zero.
    fileprivate func string(at offset: Int) -> [UInt8] {
        Array(self[offset...].prefix { $0 != 0 })
    }

    /// Appends each number as four bytes, the least significant first.
    fileprivate mutating func append(littleEndian numbers: [UInt32]) {
        for number in numbers { self += [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: number >> $0) } }
    }

    /// Puts a number in place of the four bytes at `offset`, the least significant first.
    fileprivate mutating func replace(littleEndian number: UInt32, at offset: Int) {
        replaceSubrange(offset..<(offset + 4), with: [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: number >> $0) })
    }
}
