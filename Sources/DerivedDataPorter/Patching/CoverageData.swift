import CryptoKit
import Foundation
import zlib

/// Coverage data, which holds paths in forms that a search for a path does not find.
///
/// A file compiled with code coverage lists its source files in the section `__llvm_covmap`,
/// compressed with zlib, and each function record in `__llvm_covfun` names its list by a hash of
/// the list as it is stored. Linking keeps the lists of all object files, so an executable has
/// one per compiled file. A list is written again with the new paths, where the old one lies:
///
/// - as the compiler writes it, if that takes no more room than the old list has;
/// - else with the names written relative to a directory. The first entry of a list is a
///   directory that a reader joins relative names to; the compiler puts the directory it ran in
///   there and writes every name in full;
/// - else not compressed.
///
/// Room that is left is filled with zeros, and every function record gets the hash of its list
/// as it is now. A list that fits in none of these ways stays as it is, and so does all coverage
/// data of an image that is not laid out as expected.
///
/// The name of a function that is private to its file begins with the file's path. The names
/// lie in `__llvm_prf_names`, compressed as well, and a hash of each in the function's counters
/// and in its function record. A profile, the counters of one run of the program, finds a
/// function by that hash. So the names stay as they are, and so do profiles (`.profraw`,
/// `.profdata`): a profile made before the move still fits, a coverage report lists every file
/// under its new path, and such a function with the old path in front of its name until its
/// file is compiled again. Replacing the path in a name would lose the counters of the function.
enum CoverageData {
    struct Outcome: Sendable {
        /// Lists of source files that name the new paths now.
        var rewritten = 0
        /// Lists that name a moved path and have no room for the new one.
        var kept = 0
        /// Images whose coverage data is not laid out as expected. They stay as they are.
        var unknown = 0
        /// Images whose names of functions are not compressed and hold a moved path, which stays.
        var plainNames = 0
    }

    private static let listSection = "__llvm_covmap"
    private static let functionSection = "__llvm_covfun"
    private static let nameSection = "__llvm_prf_names"

    /// The versions of the format whose lists are read here: the ones that begin with a directory
    /// (LLVM 13 and later), numbered from zero as in the file.
    private static let versions: ClosedRange<UInt32> = 5...6

    /// What a profile begins with: one that `llvm-profdata merge` wrote, and one that a program
    /// of 64 or of 32 bits wrote when it ended.
    private static let profileMagics: [[UInt8]] = [
        [0xff, 0x6c, 0x70, 0x72, 0x6f, 0x66, 0x69, 0x81],
        [0x81, 0x72, 0x66, 0x6f, 0x72, 0x70, 0x6c, 0xff],
        [0x81, 0x52, 0x66, 0x6f, 0x72, 0x70, 0x6c, 0xff],
    ]

    /// Whether the file at `path` is a profile.
    static func isProfile(fileAt path: String) -> Bool {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard let start = MachOFile.read(0..<8, from: descriptor) else { return false }
        return isProfile(startingWith: start)
    }

    /// Whether a file that begins with these bytes is a profile.
    static func isProfile(startingWith start: some Collection<UInt8>) -> Bool {
        profileMagics.contains(Array(start.prefix(8)))
    }

    /// Whether an image of the file at `path` has lists of source files or names of functions.
    static func isPresent(inFileAt path: String) -> Bool {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return MachOFile.images(descriptor: descriptor).contains { image in
            MachOFile.sections(descriptor: descriptor, image: image)
                .contains { $0.name == listSection || $0.name == nameSection }
        }
    }

    /// Writes the lists of source files in the file behind `descriptor` with the new paths, and
    /// puts the names of functions back as they were.
    ///
    /// `replaced` is what was just replaced in the file as bytes, sorted by offset. Lists and
    /// names that are not compressed are among it; the hashes that stand for them elsewhere are
    /// the ones of the bytes that were there.
    static func relocate(
        descriptor: Int32, patterns: [BytePattern], hashes: PathHashes,
        replaced: [(offset: Int, pattern: BytePattern)]
    ) -> Outcome {
        var outcome = Outcome()
        for image in MachOFile.images(descriptor: descriptor) {
            let sections = MachOFile.sections(descriptor: descriptor, image: image)
            for names in sections where names.name == nameSection {
                guard let current = MachOFile.read(names.range, from: descriptor) else { continue }
                let original = undoing(replaced, in: current, at: names.range.lowerBound)
                if original != current, write(original, at: names.range.lowerBound, descriptor: descriptor) {
                    outcome.plainNames += 1
                }
            }
            guard let lists = sections.first(where: { $0.name == listSection }) else { continue }
            let functions = sections.first { $0.name == functionSection }
            guard
                let rewritten = relocateLists(
                    descriptor: descriptor, lists: lists.range, functions: functions?.range, patterns: patterns,
                    hashes: hashes, replaced: replaced)
            else {
                outcome.unknown += 1
                continue
            }
            outcome.rewritten += rewritten.lists
            outcome.kept += rewritten.kept
        }
        return outcome
    }

    /// The lists of one image, and its function records. Returns how many lists name the new
    /// paths now and how many had no room for them, or nil if the image is not laid out as
    /// expected; then nothing of it is changed.
    private static func relocateLists(
        descriptor: Int32, lists listRange: Range<Int>, functions functionRange: Range<Int>?,
        patterns: [BytePattern], hashes: PathHashes, replaced: [(offset: Int, pattern: BytePattern)]
    ) -> (lists: Int, kept: Int)? {
        guard let current = MachOFile.read(listRange, from: descriptor) else { return nil }
        // Function records know a list by the hash of the bytes it had before anything was replaced.
        let original = undoing(replaced, in: current, at: listRange.lowerBound)
        func leaveAlone() -> (lists: Int, kept: Int)? {
            if original != current { write(original, at: listRange.lowerBound, descriptor: descriptor) }
            return nil
        }

        var lists = original
        var references: [UInt64: UInt64] = [:]
        var kept = 0
        var position = 0
        while position + 16 <= lists.count, lists[position...].contains(where: { $0 != 0 }) {
            // Four numbers: function records and the size of their mappings, which have been in
            // a section of their own since version 4, the size of the list, the version.
            guard lists.littleEndian(at: position) == 0, let size = lists.littleEndian(at: position + 4),
                lists.littleEndian(at: position + 8) == 0, let version = lists.littleEndian(at: position + 12),
                versions.contains(version), position + 16 + Int(size) <= lists.count
            else { return leaveAlone() }
            let region = (position + 16)..<(position + 16 + Int(size))
            switch relisted(Array(lists[region]), patterns: patterns, hashes: hashes) {
            case .unknown: return leaveAlone()
            case .unchanged: break
            case .kept: kept += 1
            case .rewritten(let list):
                references[reference(of: lists[region])] = reference(of: list)
                lists.replaceSubrange(region, with: list)
            }
            position = region.upperBound + padding(after: region.upperBound)
        }

        // The function records, each with the hash of its list.
        var records: [UInt8] = []
        var oldRecords: [UInt8] = []
        if !references.isEmpty, let functionRange {
            guard let bytes = MachOFile.read(functionRange, from: descriptor),
                let repointed = repointed(bytes, references: references)
            else { return leaveAlone() }
            records = repointed
            oldRecords = bytes
        }

        guard lists == current || write(lists, at: listRange.lowerBound, descriptor: descriptor) else {
            return leaveAlone()
        }
        if let functionRange, records != oldRecords,
            !write(records, at: functionRange.lowerBound, descriptor: descriptor)
        {
            // Lists without their function records would be worse than the old lists.
            write(oldRecords, at: functionRange.lowerBound, descriptor: descriptor)
            write(original, at: listRange.lowerBound, descriptor: descriptor)
            return nil
        }
        return (references.count, kept)
    }

    /// How far it is from `offset` of a section to the next multiple of eight, where the next list
    /// or function record begins. Both are placed at addresses that eight divides, and so are
    /// their sections; where a section lies in an object file says nothing about that.
    private static func padding(after offset: Int) -> Int { (8 - offset % 8) % 8 }

    @discardableResult
    private static func write(_ bytes: [UInt8], at offset: Int, descriptor: Int32) -> Bool {
        pwrite(descriptor, bytes, bytes.count, off_t(offset)) == bytes.count
    }

    /// `bytes`, which lie at `offset` of the file, as they were before `replaced` was replaced.
    private static func undoing(_ replaced: [(offset: Int, pattern: BytePattern)], in bytes: [UInt8], at offset: Int)
        -> [UInt8]
    {
        var low = 0
        var high = replaced.count
        while low < high {
            let middle = (low + high) / 2
            if replaced[middle].offset < offset { low = middle + 1 } else { high = middle }
        }
        guard low < replaced.count, replaced[low].offset < offset + bytes.count else { return bytes }
        var result = bytes
        while low < replaced.count, replaced[low].offset + replaced[low].pattern.old.count <= offset + bytes.count {
            let start = replaced[low].offset - offset
            result.replaceSubrange(start..<(start + replaced[low].pattern.old.count), with: replaced[low].pattern.old)
            low += 1
        }
        return result
    }

    /// The function records with the hash of each one's list as it is now, or nil if they do
    /// not lie one after the other as expected. A record is two numbers of eight bytes around
    /// one of four, the size of what follows, then the hash of its list in eight bytes.
    private static func repointed(_ records: [UInt8], references: [UInt64: UInt64]) -> [UInt8]? {
        var result = records
        var position = 0
        while position + 28 <= records.count, records[position...].contains(where: { $0 != 0 }) {
            guard let size = records.littleEndian(at: position + 8) else { return nil }
            let end = position + 28 + Int(size)
            guard end <= records.count else { return nil }
            let reference = records[(position + 20)..<(position + 28)].reversed()
                .reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if let new = references[reference] {
                result.replaceSubrange(
                    (position + 20)..<(position + 28), with: (0..<8).map { UInt8(truncatingIfNeeded: new >> ($0 * 8)) })
            }
            position = end + padding(after: end)
        }
        return result
    }

    /// What a function record names its list by: the first half of the MD5 of the list as it is stored.
    private static func reference(of list: some DataProtocol) -> UInt64 {
        Array(Insecure.MD5.hash(data: list)).prefix(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
}

// MARK: - One list

extension CoverageData {
    private enum Relisting {
        /// The list is not written as expected.
        case unknown
        /// It names no moved path.
        case unchanged
        /// It names one and has no room for the new one.
        case kept
        /// The list with the new paths, as large as the old one.
        case rewritten([UInt8])
    }

    /// A list begins with three numbers: how many names it has, how long they are together and
    /// how long compressed, which is zero if they are not. Each name follows its own length.
    private static func relisted(_ region: [UInt8], patterns: [BytePattern], hashes: PathHashes) -> Relisting {
        var position = 0
        guard let count = region.unsignedLEB(at: &position, before: region.count), count > 0,
            let length = region.unsignedLEB(at: &position, before: region.count),
            let packedLength = region.unsignedLEB(at: &position, before: region.count),
            length <= 1 << 28, packedLength <= UInt64(region.count - position),
            packedLength > 0 || length <= UInt64(region.count - position)
        else { return .unknown }
        let stored = Array(region[position..<(position + Int(packedLength > 0 ? packedLength : length))])
        guard let plain = packedLength > 0 ? inflated(stored, length: Int(length)) : stored,
            let names = names(in: plain, count: Int(count))
        else { return .unknown }

        // Each name by itself, as a path is replaced in text: a name can be all of a moved path.
        var replacements = 0
        let renamed = names.map { name -> [UInt8] in
            var name = name
            for pattern in patterns { replacements += pattern.apply(to: &name) }
            replacements += hashes.apply(to: &name)
            return name
        }
        guard replacements > 0 else { return .unchanged }

        func fitted(_ list: [UInt8]) -> Relisting? {
            guard list.count <= region.count else { return nil }
            return .rewritten(list + [UInt8](repeating: 0, count: region.count - list.count))
        }
        if let list = packed(renamed), let fit = fitted(list) { return fit }
        let forms = relativeForms(of: renamed)
        for form in forms {
            if let list = packed(form), let fit = fitted(list) { return fit }
        }
        // A list of one or two sources hardly packs at all: as it is, it can be the smaller one.
        for form in [renamed] + forms {
            let text = form.flatMap { leb($0.count) + $0 }
            if let fit = fitted(leb(form.count) + leb(text.count) + [0] + text) { return fit }
        }
        return .kept
    }

    private static func names(in bytes: [UInt8], count: Int) -> [[UInt8]]? {
        var names: [[UInt8]] = []
        var position = 0
        while position < bytes.count, names.count < count {
            guard let length = bytes.unsignedLEB(at: &position, before: bytes.count),
                length <= UInt64(bytes.count - position)
            else { return nil }
            names.append(Array(bytes[position..<(position + Int(length))]))
            position += Int(length)
        }
        return names.count == count && position == bytes.count ? names : nil
    }

    /// The list as the compiler writes it: compressed as well as zlib can.
    private static func packed(_ names: [[UInt8]]) -> [UInt8]? {
        let text = names.flatMap { leb($0.count) + $0 }
        var length = compressBound(uLong(text.count))
        var stream = [UInt8](repeating: 0, count: Int(length))
        guard compress2(&stream, &length, text, uLong(text.count), Z_BEST_COMPRESSION) == Z_OK else { return nil }
        return leb(names.count) + leb(text.count) + leb(Int(length)) + stream.prefix(Int(length))
    }

    private static func inflated(_ stream: [UInt8], length: Int) -> [UInt8]? {
        var result = [UInt8](repeating: 0, count: max(length, 1))
        var written = uLong(length)
        guard uncompress(&result, &written, stream, uLong(stream.count)) == Z_OK, written == length else { return nil }
        return Array(result.prefix(length))
    }

    private static func leb(_ number: Int) -> [UInt8] {
        var rest = UInt64(number)
        var bytes: [UInt8] = []
        repeat {
            let low = UInt8(rest & 0x7f)
            rest >>= 7
            bytes.append(rest == 0 ? low : low | 0x80)
        } while rest != 0
        return bytes
    }

    /// How many directories are tried to write a list relative to.
    private static let directoriesTried = 12

    /// The list with a directory in place of its first entry and the names below that directory
    /// written relative to it: for the directories above the names, the one above most of them
    /// first.
    ///
    /// A reader joins a relative name to the first entry and tidies up the result, so this is
    /// only for names that are tidy already: absolute, without `.`, `..` and empty parts.
    private static func relativeForms(of names: [[UInt8]]) -> [[[UInt8]]] {
        let slash = UInt8(ascii: "/")
        func isTidy(_ name: [UInt8]) -> Bool {
            name.count > 1 && name[0] == slash
                && name.dropFirst().split(separator: slash, omittingEmptySubsequences: false).allSatisfy {
                    !$0.isEmpty && $0 != [UInt8(ascii: ".")][...] && $0 != [UInt8(ascii: "."), UInt8(ascii: ".")][...]
                }
        }
        let files = names.dropFirst()
        guard !files.isEmpty, files.allSatisfy(isTidy) else { return [] }
        var uses: [[UInt8]: Int] = [:]
        for file in files {
            for index in file.indices.dropFirst() where file[index] == slash {
                uses[Array(file[..<index]), default: 0] += 1
            }
        }
        let directories = uses.sorted {
            ($0.value, $0.key.count) != ($1.value, $1.key.count)
                ? ($0.value, $0.key.count) > ($1.value, $1.key.count) : $0.key.lexicographicallyPrecedes($1.key)
        }
        return directories.prefix(directoriesTried).map { directory, _ in
            let beginning = directory + [slash]
            return [directory] + files.map { $0.starts(with: beginning) ? Array($0.dropFirst(beginning.count)) : $0 }
        }
    }
}
