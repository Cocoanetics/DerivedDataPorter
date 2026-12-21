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
    ///
    /// Only the load commands and the signature are read whole. The pages are read and hashed a
    /// few at a time: a test bundle can be larger than a gigabyte, and several are patched at once.
    static func rehash(descriptor: Int32) -> Bool {
        var changed = false
        for slice in slices(descriptor: descriptor) {
            guard let range = signatureRange(descriptor: descriptor, slice: slice),
                var signature = MachOFile.read(range, from: descriptor)
            else { continue }
            for directory in codeDirectories(in: signature) {
                changed =
                    rehash(
                        directory: directory, signature: &signature, at: range.lowerBound, slice: slice,
                        descriptor: descriptor) || changed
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
        return slices(descriptor: descriptor).contains { signatureRange(descriptor: descriptor, slice: $0) != nil }
    }

    /// The size of the file behind `descriptor`.
    private static func size(of descriptor: Int32) -> Int? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return Int(info.st_size)
    }

    private static let thinMagic: [UInt8] = [0xcf, 0xfa, 0xed, 0xfe]
    private static let fatMagic: [UInt8] = [0xca, 0xfe, 0xba, 0xbe]
    private static let loadCommandCodeSignature: UInt32 = 0x1d
    private static let codeDirectoryMagic: UInt32 = 0xfade_0c02
    private static let superBlobMagic: UInt32 = 0xfade_0cc0

    /// The byte ranges of the 64-bit Mach-O images in the file: itself, or the slices of a fat file.
    private static func slices(descriptor: Int32) -> [Range<Int>] {
        guard let size = size(of: descriptor), size >= 32, let start = MachOFile.read(0..<8, from: descriptor) else {
            return []
        }
        if Array(start[0..<4]) == thinMagic { return [0..<size] }
        guard Array(start[0..<4]) == fatMagic, let count = start.bigEndian(at: 4), count < 32,
            let entries = MachOFile.read(8..<(8 + 20 * Int(count)), from: descriptor)
        else { return [] }
        return (0..<Int(count)).compactMap { index in
            let entry = index * 20
            guard let offset = entries.bigEndian(at: entry + 8), let length = entries.bigEndian(at: entry + 12) else {
                return nil
            }
            let range = Int(offset)..<(Int(offset) + Int(length))
            guard range.upperBound <= size, range.count >= 32,
                MachOFile.read(range.lowerBound..<(range.lowerBound + 4), from: descriptor) == thinMagic
            else { return nil }
            return range
        }
    }

    /// Where the signature of one image lies in the file, from its `LC_CODE_SIGNATURE` command.
    private static func signatureRange(descriptor: Int32, slice: Range<Int>) -> Range<Int>? {
        guard let size = size(of: descriptor),
            let header = MachOFile.read(slice.lowerBound..<(slice.lowerBound + 32), from: descriptor),
            let commandCount = header.littleEndian(at: 16), let commandsSize = header.littleEndian(at: 20),
            commandsSize <= 1 << 22,
            let commands = MachOFile.read(
                (slice.lowerBound + 32)..<(slice.lowerBound + 32 + Int(commandsSize)), from: descriptor)
        else { return nil }
        var position = 0
        for _ in 0..<commandCount {
            guard let command = commands.littleEndian(at: position),
                let length = commands.littleEndian(at: position + 4), length >= 8
            else { return nil }
            if command == loadCommandCodeSignature {
                guard let offset = commands.littleEndian(at: position + 8),
                    let signatureSize = commands.littleEndian(at: position + 12)
                else { return nil }
                let range = (slice.lowerBound + Int(offset))..<(slice.lowerBound + Int(offset) + Int(signatureSize))
                return range.upperBound <= size ? range : nil
            }
            position += Int(length)
        }
        return nil
    }

    /// The offsets of all code directories in a signature; there is one per hash algorithm.
    private static func codeDirectories(in signature: [UInt8]) -> [Int] {
        guard signature.bigEndian(at: 0) == superBlobMagic, let count = signature.bigEndian(at: 8), count < 64 else {
            return []
        }
        return (0..<Int(count)).compactMap { index in
            guard let offset = signature.bigEndian(at: 12 + index * 8 + 4) else { return nil }
            return signature.bigEndian(at: Int(offset)) == codeDirectoryMagic ? Int(offset) : nil
        }
    }

    /// How many bytes of pages are read at a time.
    private static let chunkSize = 1 << 20

    /// Rehashes the pages of `slice` that one code directory covers. `signature` holds the bytes of
    /// the signature, which begins at `start` in the file.
    private static func rehash(
        directory: Int, signature: inout [UInt8], at start: Int, slice: Range<Int>, descriptor: Int32
    ) -> Bool {
        guard let hashOffset = signature.bigEndian(at: directory + 16),
            let slotCount = signature.bigEndian(at: directory + 28),
            let codeLimit = signature.bigEndian(at: directory + 32), directory + 40 <= signature.count,
            let size = size(of: descriptor)
        else { return false }
        let hashSize = Int(signature[directory + 36])
        let hashType = signature[directory + 37]
        let pageSize = 1 << Int(signature[directory + 39])
        // 1 is SHA-1, 2 is SHA-256; SHA-256 truncated to 20 bytes (3) and SHA-384 (4) do not occur in build products.
        guard hashType == 1 || hashType == 2, hashSize == (hashType == 1 ? 20 : 32), pageSize >= 4096 else {
            return false
        }
        let end = slice.lowerBound + Int(codeLimit)
        guard end <= size else { return false }

        let pagesPerChunk = max(1, chunkSize / pageSize)
        var chunk = [UInt8](repeating: 0, count: min(pagesPerChunk * pageSize, max(0, end - slice.lowerBound)))
        var changed = false
        var first = 0
        while first < Int(slotCount) {
            let chunkStart = slice.lowerBound + first * pageSize
            guard chunkStart < end else { break }
            let length = min(chunk.count, end - chunkStart)
            guard pread(descriptor, &chunk, length, off_t(chunkStart)) == length else { return changed }
            for slot in first..<min(first + pagesPerChunk, Int(slotCount)) {
                let pageStart = (slot - first) * pageSize
                guard pageStart < length else { break }
                let page = chunk[pageStart..<min(pageStart + pageSize, length)]
                let hash = hashType == 1 ? Array(Insecure.SHA1.hash(data: page)) : Array(SHA256.hash(data: page))
                let position = directory + Int(hashOffset) + slot * hashSize
                guard position + hashSize <= signature.count else { return changed }
                if Array(signature[position..<position + hashSize]) != hash {
                    guard pwrite(descriptor, hash, hashSize, off_t(start + position)) == hashSize else {
                        return changed
                    }
                    signature.replaceSubrange(position..<position + hashSize, with: hash)
                    changed = true
                }
            }
            first += pagesPerChunk
        }
        return changed
    }
}
