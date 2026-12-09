import Foundation

/// Where the 64-bit Mach-O images of a file lie, and the sections of each.
enum MachOFile {
    struct Section {
        let name: String
        /// The segment the section says it belongs to. An object file has one segment without a
        /// name, and only its sections name theirs.
        let segment: String
        /// Where the section lies in the file.
        let range: Range<Int>
        let relocationCount: UInt32
    }

    private static let thinMagic: UInt32 = 0xfeed_facf
    private static let fatMagic: UInt32 = 0xcafe_babe
    private static let archiveMagic = Array("!<arch>\n".utf8)
    private static let loadCommandSegment: UInt32 = 0x19

    /// Whether a file with these contents can hold images at all: whether it begins as an image,
    /// a universal file or a static library does.
    static func mayHoldImages(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count >= 8 else { return false }
        let start = Array(bytes.prefix(8))
        return start.littleEndian(at: 0) == thinMagic || start.bigEndian(at: 0) == fatMagic || start == archiveMagic
    }

    static func read(_ range: Range<Int>, from descriptor: Int32) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: range.count)
        guard pread(descriptor, &bytes, bytes.count, off_t(range.lowerBound)) == bytes.count else { return nil }
        return bytes
    }

    /// Where the images begin in the part of the file from `start` to `end`: at its start, one
    /// in each slice of a universal file, or one in each object file of a static library. A slice
    /// is a part like the file, but not a universal one again.
    static func images(descriptor: Int32, from start: Int = 0, to end: Int = .max, slices: Bool = true) -> [Int] {
        guard let magic = read(start..<(start + 8), from: descriptor) else { return [] }
        if magic.littleEndian(at: 0) == thinMagic { return [start] }
        if magic.bigEndian(at: 0) == fatMagic {
            guard slices, let count = magic.bigEndian(at: 4), count < 32,
                let entries = read((start + 8)..<(start + 8 + 20 * Int(count)), from: descriptor)
            else { return [] }
            return (0..<Int(count)).flatMap { index -> [Int] in
                // Of the five numbers of a slice the third says where it begins and the fourth how large it is.
                guard let offset = entries.bigEndian(at: 20 * index + 8),
                    let size = entries.bigEndian(at: 20 * index + 12)
                else { return [] }
                let slice = start + Int(offset)
                return images(descriptor: descriptor, from: slice, to: slice + Int(size), slices: false)
            }
        }
        guard magic == archiveMagic else { return [] }
        // A static library. Each member has a header of 60 bytes of text that ends in "`\n": the
        // name in the first 16, the size in ten from the 48th on. A name that does not fit there
        // follows the header, `#1/<length>` stands in its place, and it counts as content.
        // Members begin at even offsets.
        var found: [Int] = []
        var position = start + 8
        while position + 60 <= end, let header = read(position..<(position + 60), from: descriptor),
            header[58] == 0x60, header[59] == 0x0a,
            let size = UInt64(headerText(header[48..<58]))
        {
            let name = headerText(header[..<16])
            let content = position + 60 + Int(name.hasPrefix("#1/") ? UInt32(name.dropFirst(3)) ?? 0 : 0)
            if read(content..<(content + 4), from: descriptor)?.littleEndian(at: 0) == thinMagic {
                found.append(content)
            }
            position += 60 + Int(size) + Int(size % 2)
        }
        return found
    }

    /// A field of a member's header, which is filled up with spaces.
    private static func headerText(_ field: ArraySlice<UInt8>) -> String {
        String(decoding: field, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// The sections of the image that begins at `image` which have bytes in the file; with
    /// `segment`, only the ones that say they belong to it.
    static func sections(descriptor: Int32, image: Int, segment: String? = nil) -> [Section] {
        guard let header = read(image..<(image + 32), from: descriptor), let commandCount = header.littleEndian(at: 16),
            let size = header.littleEndian(at: 20), size <= 1 << 22,
            let commands = read((image + 32)..<(image + 32 + Int(size)), from: descriptor)
        else { return [] }
        var sections: [Section] = []
        var position = 0
        for _ in 0..<commandCount {
            guard let command = commands.littleEndian(at: position),
                let length = commands.littleEndian(at: position + 4), length >= 8
            else { break }
            if command == loadCommandSegment, let sectionCount = commands.littleEndian(at: position + 64) {
                for index in 0..<Int(sectionCount) {
                    // A section's name and its segment's take 16 bytes each, then come address and size.
                    let start = position + 72 + 80 * index
                    guard start + 80 <= commands.count, let size = commands.littleEndian(at: start + 40),
                        commands.littleEndian(at: start + 44) == 0, let offset = commands.littleEndian(at: start + 48),
                        let relocationCount = commands.littleEndian(at: start + 60)
                    else { break }
                    func text(_ range: Range<Int>) -> String {
                        String(decoding: commands[range].prefix { $0 != 0 }, as: UTF8.self)
                    }
                    // A section without bytes in the file, as a file of debug symbols has for
                    // the code it belongs to, says that it begins where the file does.
                    let owner = text((start + 16)..<(start + 32))
                    guard segment == nil || owner == segment, offset > 0 else { continue }
                    let range = (image + Int(offset))..<(image + Int(offset) + Int(size))
                    sections.append(
                        Section(
                            name: text(start..<(start + 16)), segment: owner, range: range,
                            relocationCount: relocationCount))
                }
            }
            position += Int(length)
        }
        return sections
    }
}

extension Array where Element == UInt8 {
    /// The number in LEB128 at `position`, which moves past it; nil if it does not end before
    /// `limit`.
    func unsignedLEB(at position: inout Int, before limit: Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while position >= 0, position < Swift.min(limit, count), shift < 64 {
            let byte = self[position]
            position += 1
            value |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }
}
