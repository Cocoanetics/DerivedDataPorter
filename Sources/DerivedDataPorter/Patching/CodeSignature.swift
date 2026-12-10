import CryptoKit
import Foundation

/// Brings the page hashes of a Mach-O file's code signature back in line with its contents.
///
/// The linker gives every arm64 executable, library and bundle an ad-hoc signature: a table with
/// one hash per page of the file. Replacing a path inside the file leaves that table stale, and
/// the kernel then refuses to load the file. The table has a fixed size, so the hashes can be
/// recomputed in place. A signature made with a real identity also signs the table itself; that
/// part cannot be redone here, and the build signs such products again anyway.
enum CodeSignature {
    /// Recomputes the page hashes of the file behind `descriptor`, which must be open for reading
    /// and writing. Returns whether anything changed.
    static func rehash(descriptor: Int32) -> Bool {
        guard var file = contents(descriptor: descriptor) else { return false }
        var changed = false
        for slice in slices(of: file) {
            guard let signature = signatureRange(in: file, slice: slice) else { continue }
            for directory in codeDirectories(in: file, signature: signature) {
                changed = rehash(directory: directory, slice: slice, file: &file, descriptor: descriptor) || changed
            }
        }
        return changed
    }

    /// Whether a file holds signed code: a program, a library or a bundle as the linker writes it
    /// for arm64, which the system checks against its signature whenever it runs or loads it.
    static func isPresent(inFileAt path: String) -> Bool {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard let file = contents(descriptor: descriptor) else { return false }
        return slices(of: file).contains { signatureRange(in: file, slice: $0) != nil }
    }

    /// The whole file behind `descriptor`, if it is a Mach-O file or a universal one.
    private static func contents(descriptor: Int32) -> [UInt8]? {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size >= 32 else { return nil }
        var magic = [UInt8](repeating: 0, count: 4)
        guard pread(descriptor, &magic, 4, 0) == 4, isMachO(magic) else { return nil }

        var file = [UInt8](repeating: 0, count: Int(info.st_size))
        guard pread(descriptor, &file, file.count, 0) == file.count else { return nil }
        return file
    }

    private static let thinMagic: [UInt8] = [0xcf, 0xfa, 0xed, 0xfe]
    private static let fatMagic: [UInt8] = [0xca, 0xfe, 0xba, 0xbe]
    private static let loadCommandCodeSignature: UInt32 = 0x1d
    private static let codeDirectoryMagic: UInt32 = 0xfade_0c02
    private static let superBlobMagic: UInt32 = 0xfade_0cc0

    private static func isMachO(_ magic: [UInt8]) -> Bool { magic == thinMagic || magic == fatMagic }

    /// The byte ranges of the 64-bit Mach-O images in the file: itself, or the slices of a fat file.
    private static func slices(of file: [UInt8]) -> [Range<Int>] {
        if Array(file[0..<4]) == thinMagic { return [0..<file.count] }
        guard let count = file.bigEndian(at: 4), count < 32 else { return [] }
        return (0..<Int(count)).compactMap { index in
            let entry = 8 + index * 20
            guard let offset = file.bigEndian(at: entry + 8), let size = file.bigEndian(at: entry + 12) else {
                return nil
            }
            let range = Int(offset)..<(Int(offset) + Int(size))
            guard range.upperBound <= file.count, range.count >= 32,
                Array(file[range.lowerBound..<range.lowerBound + 4]) == thinMagic
            else { return nil }
            return range
        }
    }

    /// Where the signature of one image lies in the file, from its `LC_CODE_SIGNATURE` command.
    private static func signatureRange(in file: [UInt8], slice: Range<Int>) -> Range<Int>? {
        guard let commandCount = file.littleEndian(at: slice.lowerBound + 16) else { return nil }
        var position = slice.lowerBound + 32
        for _ in 0..<commandCount {
            guard let command = file.littleEndian(at: position), let size = file.littleEndian(at: position + 4),
                size >= 8
            else { return nil }
            if command == loadCommandCodeSignature {
                guard let offset = file.littleEndian(at: position + 8),
                    let length = file.littleEndian(at: position + 12)
                else { return nil }
                let range = (slice.lowerBound + Int(offset))..<(slice.lowerBound + Int(offset) + Int(length))
                return range.upperBound <= file.count ? range : nil
            }
            position += Int(size)
        }
        return nil
    }

    /// The offsets of all code directories in a signature; there is one per hash algorithm.
    private static func codeDirectories(in file: [UInt8], signature: Range<Int>) -> [Int] {
        let start = signature.lowerBound
        guard file.bigEndian(at: start) == superBlobMagic, let count = file.bigEndian(at: start + 8), count < 64
        else { return [] }
        return (0..<Int(count)).compactMap { index in
            guard let offset = file.bigEndian(at: start + 12 + index * 8 + 4) else { return nil }
            let blob = start + Int(offset)
            return file.bigEndian(at: blob) == codeDirectoryMagic ? blob : nil
        }
    }

    private static func rehash(directory: Int, slice: Range<Int>, file: inout [UInt8], descriptor: Int32) -> Bool {
        guard let hashOffset = file.bigEndian(at: directory + 16), let slotCount = file.bigEndian(at: directory + 28),
            let codeLimit = file.bigEndian(at: directory + 32), directory + 40 <= file.count
        else { return false }
        let hashSize = Int(file[directory + 36])
        let hashType = file[directory + 37]
        let pageSize = 1 << Int(file[directory + 39])
        // 1 is SHA-1, 2 is SHA-256; SHA-256 truncated to 20 bytes (3) and SHA-384 (4) do not occur in build products.
        guard hashType == 1 || hashType == 2, hashSize == (hashType == 1 ? 20 : 32), pageSize >= 4096 else {
            return false
        }
        let end = slice.lowerBound + Int(codeLimit)
        guard end <= file.count else { return false }

        var changed = false
        for slot in 0..<Int(slotCount) {
            let pageStart = slice.lowerBound + slot * pageSize
            guard pageStart < end else { break }
            let page = file[pageStart..<min(pageStart + pageSize, end)]
            let hash = hashType == 1 ? Array(Insecure.SHA1.hash(data: page)) : Array(SHA256.hash(data: page))
            let position = directory + Int(hashOffset) + slot * hashSize
            guard position + hashSize <= file.count else { return changed }
            if Array(file[position..<position + hashSize]) != hash {
                guard pwrite(descriptor, hash, hashSize, off_t(position)) == hashSize else { return changed }
                file.replaceSubrange(position..<position + hashSize, with: hash)
                changed = true
            }
        }
        return changed
    }
}
