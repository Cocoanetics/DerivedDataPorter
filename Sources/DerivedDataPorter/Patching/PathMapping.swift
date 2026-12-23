import Foundation

/// One byte pattern to find and its same-length replacement.
struct BytePattern: Sendable {
    /// Where an occurrence counts.
    enum Context: Sendable, Equatable {
        case anywhere
        /// Only as the beginning of a MessagePack string or binary value, i.e. right after its
        /// length header. Used for short patterns that would match too much anywhere else.
        case startOfPackedValue
        /// Only where the path ends: at the end of the data, before a separator, or as a whole
        /// MessagePack value. Used for a folder whose name could begin a sibling's name.
        case wholePath
        /// Only as the beginning of a C string, directly or after one of these beginnings, and only
        /// where the string goes on to name something in one of these folders: the end of a path
        /// that is written relative to a folder above it.
        case relativePath(after: [[UInt8]], inside: [String])
    }

    /// What stands beside a moved folder under a name that begins with the folder's own: how each
    /// such name goes on. `Shared` for `/work/AppAShared` beside `/work/AppA`.
    struct Siblings: Sendable, Equatable {
        /// Beside the folder that `old` names, and beside the one that `new` names.
        var ofOld: [[UInt8]] = []
        var ofNew: [[UInt8]] = []
    }

    let old: [UInt8]
    let new: [UInt8]
    var context = Context.anywhere
    /// An occurrence that goes on like one of these names is the path or the name of that other
    /// folder. It has not moved, so the occurrence stays as it is.
    var siblings = Siblings()

    /// Whether the occurrence at `offset` of `bytes` is one to replace. `reversed` is true where a
    /// replacement is undone: what was looked up in the file system when it was made is not looked
    /// up again.
    func accepts(_ bytes: UnsafeRawBufferPointer, at offset: Int, reversed: Bool = false) -> Bool {
        guard !namesSibling(bytes, at: offset, reversed: reversed) else { return false }
        switch context {
        case .anywhere:
            return true
        case .startOfPackedValue:
            guard let length = Self.packedLength(endingBefore: offset, in: bytes) else { return false }
            return length >= old.count
        case .wholePath:
            let end = offset + old.count
            // "/" continues the path; the others end a path in text, JSON, plists and C strings.
            if end == bytes.count || Self.pathTerminators.contains(bytes[end]) { return true }
            return Self.packedLength(endingBefore: offset, in: bytes) == old.count
        case .relativePath(let beginnings, let folders):
            let begins = beginnings.contains { beginning in
                let start = offset - beginning.count
                guard start == 0 || (start > 0 && bytes[start - 1] == 0) else { return false }
                return zip(beginning, bytes[start..<offset]).allSatisfy { $0 == $1 }
            }
            guard begins, !reversed else { return begins }
            // A source folder can have the name of the moved folder, as in `App/App/Main.swift`,
            // and is written the same way relative to the checkout. What tells the two apart is
            // whether the rest of the string names something in the moved folder.
            let rest = bytes[(offset + old.count)...].prefix(Self.longestPath + 1).prefix { $0 != 0 }
            guard rest.count <= Self.longestPath else { return false }
            return folders.contains { folder in
                let path = Array(folder.utf8) + [UInt8(ascii: "/")] + rest + [0]
                return path.withUnsafeBytes { access($0.bindMemory(to: CChar.self).baseAddress, F_OK) == 0 }
            }
        }
    }

    /// Whether the occurrence at `offset` begins the name of something beside the moved folder,
    /// as `/work/AppA` does in `/work/AppAShared/Sources`.
    private func namesSibling(_ bytes: UnsafeRawBufferPointer, at offset: Int, reversed: Bool) -> Bool {
        let endings = reversed ? siblings.ofNew : siblings.ofOld
        guard !endings.isEmpty, let base = bytes.baseAddress else { return false }
        // A value that is exactly as long as the pattern is the folder itself, whatever comes after it.
        if Self.packedLength(endingBefore: offset, in: bytes) == old.count { return false }
        let end = offset + old.count
        return endings.contains { ending in
            end + ending.count <= bytes.count && memcmp(base + end, ending, ending.count) == 0
        }
    }

    private static let longestPath = Int(PATH_MAX)

    private static let pathTerminators: Set<UInt8> = Set("/\\\"'<\n\0 :;,)".utf8)

    /// The length a MessagePack string or binary header right before `offset` announces, if there is one.
    private static func packedLength(endingBefore offset: Int, in bytes: UnsafeRawBufferPointer) -> Int? {
        guard offset >= 1 else { return nil }
        let previous = bytes[offset - 1]
        // fixstr: 101xxxxx, the low five bits are the length.
        if previous & 0xe0 == 0xa0 { return Int(previous & 0x1f) }
        // str 8 (0xd9) and bin 8 (0xc4): one length byte follows the marker.
        if offset >= 2, bytes[offset - 2] == 0xd9 || bytes[offset - 2] == 0xc4 { return Int(previous) }
        return nil
    }

    /// Replaces the accepted occurrences in `bytes`; returns how many there were.
    @discardableResult
    func apply(to bytes: inout [UInt8], reversed: Bool = false) -> Int {
        let (from, to) = reversed ? (new, old) : (old, new)
        return bytes.replaceOccurrences(of: from, with: to) { accepts($0, at: $1, reversed: reversed) }
    }

    /// The same pattern in storage of its own. Each copy of a pattern counts its use of the
    /// pattern's arrays, atomically: threads that copy the same pattern for each of millions of
    /// matches wait on each other for those counts, and copies of this one count elsewhere.
    func unshared() -> BytePattern {
        var context = context
        if case .relativePath(let beginnings, let folders) = context {
            context = .relativePath(after: beginnings.map { $0 }, inside: folders.map { $0 })
        }
        return BytePattern(
            old: old.withUnsafeBufferPointer(Array.init), new: new.withUnsafeBufferPointer(Array.init),
            context: context, siblings: Siblings(ofOld: siblings.ofOld.map { $0 }, ofNew: siblings.ofNew.map { $0 }))
    }
}

extension PathMapping {
    /// A replacement that changes the length. It is made in text and in values that carry their
    /// own length, which is written anew; never in a file as bytes.
    struct Resizing: Sendable {
        let old: [UInt8]
        let new: [UInt8]

        /// Replaces the occurrences that no digit follows: both ends are a number. Returns how
        /// many there were.
        @discardableResult
        func apply(to bytes: inout [UInt8], reversed: Bool = false) -> Int {
            let (from, to) = reversed ? (new, old) : (old, new)
            return bytes.replaceOccurrences(of: from, resizingWith: to) { buffer, offset in
                let end = offset + from.count
                return end == buffer.count || !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(buffer[end])
            }
        }
    }
}

/// Why a relocation could not be done.
public struct PorterError: Error, CustomStringConvertible, Sendable {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// The set of path prefixes that move, e.g. worktree A → worktree B and DerivedData A → DerivedData B.
struct PathMapping: Sendable {
    struct Pair: Sendable {
        let old: String
        let new: String
        /// What stands beside the two folders under names that begin with theirs.
        var siblings = BytePattern.Siblings()
    }

    let pairs: [Pair]
    /// Folders above the worktree that differ, replaced only where a path ends with them.
    let ancestors: [Pair]
    /// The checkout folder's old and new name followed by ".", the start of bundle identifiers.
    let identifierPrefix: Pair?
    /// The moved folders as they are written relative to a folder above them.
    let relativePatterns: [BytePattern]
    /// The moved folders as file lists and dependency files write them, with a backslash before
    /// each space, where the other patterns do not turn that spelling into the new one already.
    let escapedPatterns: [BytePattern]
    /// Byte patterns, longest first so that a path nested in another is replaced as a whole.
    let patterns: [BytePattern]
    /// The hashes of moved paths that occur in file names, once the build folder has been read.
    var hashes = PathHashes()
    /// The hashes in the names of custom tasks, old and new, once they have been recomputed.
    var taskHashes: [BytePattern] = []
    /// The numbered folders of precompiled headers, old and new, once the numbers have been
    /// recomputed: those whose number kept its length…
    var folderNumbers: [BytePattern] = []
    /// …and those whose number has another length, which no binary file can take.
    var resizedFolders: [Resizing] = []
    /// Everything that is replaced as bytes wherever it stands.
    var bytePatterns: [BytePattern] { patterns + folderNumbers }
    /// The pairs as patterns, longest first, for replacing in strings in either direction.
    private let stringPatterns: [BytePattern]
    private let identifierBytes: (from: [UInt8], to: [UInt8])?

    /// Replacements for the checkout folder's name where it occurs on its own.
    ///
    /// When the root project is a Swift package, Xcode takes the folder name as the package
    /// identity and builds target identifiers (`PACKAGE-PRODUCT:<folder>_<product>`), bundle
    /// identifiers (`<folder>.<target>`) and the output folder of build tool plugins
    /// (`<folder>.output`) from it. The name is only replaced in those contexts, because a bare
    /// folder name such as "App" would match far too much.
    ///
    /// `siblings` is what stands beside the two folders under longer names. A pattern is not
    /// replaced where the name goes on as one of those, past the pattern's suffix if it has one.
    static func packageIdentityPairs(
        oldFolder: String, newFolder: String, siblings: BytePattern.Siblings = .init()
    ) -> [Pair] {
        guard oldFolder != newFolder, oldFolder.utf8.count == newFolder.utf8.count else { return [] }
        let contexts: [(prefix: String, suffix: String)] = [
            ("PACKAGE:", ""), ("PACKAGE-PRODUCT:", "_"), ("PACKAGE-TARGET:", ""), ("PACKAGE-RESOURCE:", ""),
            ("IDENTIFIER\":\"", "."), ("--bundle-identifier\",\"", "."),
            ("<string>", "."), ("<string>", "</string>"),
        ]
        // Folders named after the package's identity, which is the folder name in lowercase.
        let identityContexts: [(prefix: String, suffix: String)] = [
            ("/" + pluginOutputParent + "/", pluginOutputSuffix), ("/" + swiftBuildPluginOutputs + "/", "/"),
        ]
        // Where a suffix follows the name, a neighbour's name goes on past it: `AppA_Shared` beside
        // `AppA` goes on as `Shared` after `PACKAGE-PRODUCT:AppA_`.
        func endings(_ endings: [[UInt8]], after suffix: String) -> [[UInt8]] {
            let suffix = Array(suffix.utf8)
            return endings.filter { $0.count > suffix.count && $0.starts(with: suffix) }
                .map { Array($0[suffix.count...]) }
        }
        return contexts.map {
            Pair(
                old: $0.prefix + oldFolder + $0.suffix, new: $0.prefix + newFolder + $0.suffix,
                siblings: .init(
                    ofOld: endings(siblings.ofOld, after: $0.suffix), ofNew: endings(siblings.ofNew, after: $0.suffix)))
        }
            + identityContexts.map {
                Pair(
                    old: $0.prefix + oldFolder.lowercased() + $0.suffix,
                    new: $0.prefix + newFolder.lowercased() + $0.suffix)
            }
    }

    /// Whether a folder name is unlikely to occur anywhere but as that folder's name: long enough
    /// and numbered, like `MissionControl-agent-07`. Such a name can be replaced wherever it stands.
    static func isDistinctive(_ folder: String) -> Bool {
        folder.utf8.count >= 10 && folder.contains(where: \.isNumber) && folder.contains(where: \.isLetter)
    }

    /// Replacements for a distinctive checkout folder name in every spelling the build systems
    /// derive from it: as it is, lowercased (the package identity), and with everything but
    /// letters, digits and `_` turned into `_` (the Swift package name and C identifiers).
    ///
    /// This covers what `packageIdentityPairs` cannot: the package name inside compiled modules.
    ///
    /// `siblings` is what stands beside the two folders under longer names, such as
    /// `App-agent-01-shared` beside `App-agent-01`. The name is not replaced where it goes on as
    /// one of those, in the same spelling.
    static func distinctiveNamePairs(
        oldFolder: String, newFolder: String, siblings: BytePattern.Siblings = .init()
    ) -> [Pair] {
        guard oldFolder != newFolder, oldFolder.utf8.count == newFolder.utf8.count,
            isDistinctive(oldFolder), isDistinctive(newFolder)
        else { return [] }
        func mangled(_ name: String) -> String {
            String(name.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") ? $0 : "_" })
        }
        let spellings: [(String) -> String] = [
            { $0 }, { $0.lowercased() }, mangled, { mangled($0.lowercased()) },
        ]
        var seen: Set<String> = []
        return spellings.compactMap { spell in
            let pair = Pair(
                old: spell(oldFolder), new: spell(newFolder),
                siblings: .init(
                    ofOld: endings(siblings.ofOld, after: oldFolder, spelled: spell),
                    ofNew: endings(siblings.ofNew, after: newFolder, spelled: spell)))
            guard pair.old != pair.new, pair.old.utf8.count == pair.new.utf8.count, seen.insert(pair.old).inserted
            else { return nil }
            return pair
        }
    }

    /// How the names that begin with `folder` go on once they are spelled another way.
    private static func endings(
        _ endings: [[UInt8]], after folder: String, spelled spell: (String) -> String
    ) -> [[UInt8]] {
        let name = Array(spell(folder).utf8)
        return endings.compactMap { ending in
            let whole = Array(spell(folder + String(decoding: ending, as: UTF8.self)).utf8)
            return whole.count > name.count && whole.starts(with: name) ? Array(whole[name.count...]) : nil
        }
    }

    /// The pairs for folders that move, each with what stands beside it under a name that begins
    /// with its own, such as `/work/AppAShared` beside `/work/AppA`. Such a neighbour can be a
    /// package the project depends on: its path begins like the folder's, and it has not moved.
    ///
    /// A folder that moves itself is not counted as a neighbour. Its own, longer pair replaces
    /// its path, and where only its name is written, that changes with the name it begins with.
    static func folderPairs(_ folders: [(old: String, new: String)]) -> [Pair] {
        // Xcode standardizes /private/var to /var even when its invocation
        // used POSIX canonical paths. Keep both spellings: a basename alone
        // cannot relocate a checkout whose parent also moved.
        func standardized(_ path: String) -> String {
            var existing = URL(fileURLWithPath: path)
            var missing: [String] = []
            while existing.path != "/", !FileManager.default.fileExists(atPath: existing.path) {
                missing.append(existing.lastPathComponent)
                existing.deleteLastPathComponent()
            }
            return missing.reversed().reduce(existing.standardizedFileURL) { $0.appendingPathComponent($1) }.path
        }
        let folders = folders.flatMap { folder in
            let alias = (old: standardized(folder.old), new: standardized(folder.new))
            guard alias.old != folder.old, alias.new != folder.new,
                alias.old.utf8.count == alias.new.utf8.count
            else { return [folder] }
            return [folder, alias]
        }
        return folders.map { folder in
            Pair(
                old: folder.old, new: folder.new,
                siblings: .init(
                    ofOld: siblingEndings(of: folder.old, besides: folders.map(\.old)),
                    ofNew: siblingEndings(of: folder.new, besides: folders.map(\.new))))
        }
    }

    /// How the names go on that begin with the name of the folder at `path` and stand beside it:
    /// `Shared` for `/work/AppA` where there is a `/work/AppAShared`. The paths in `moved` are
    /// left out. The folder itself need not exist.
    static func siblingEndings(of path: String, besides moved: [String] = []) -> [[UInt8]] {
        let parent = (path as NSString).deletingLastPathComponent
        let name = Array((path as NSString).lastPathComponent.utf8)
        guard path.hasPrefix("/"), path != "/", !name.isEmpty else { return [] }
        let beside = (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
        let staying = beside.filter { !moved.contains(parent == "/" ? "/" + $0 : parent + "/" + $0) }
        return staying.map { Array($0.utf8) }
            .filter { $0.count > name.count && $0.starts(with: name) }
            .map { Array($0[name.count...]) }
            .sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// Under Xcode the build tool plugins of a root package write to
    /// `<pluginOutputParent>/<identity>.output`, under `swift build` to
    /// `<swiftBuildPluginOutputs>/<identity>`.
    static let pluginOutputParent = "BuildToolPluginIntermediates"
    static let pluginOutputSuffix = ".output"
    static let swiftBuildPluginOutputs = "plugins/outputs"

    /// Patterns that only find the old paths of the given folders, in both spellings, for
    /// searching without replacing. A path that goes on as the name of something beside the
    /// folder is that neighbour's and is not found. With `escaped`, a path with a space is also
    /// found as file lists and dependency files write it.
    static func patterns(finding folders: [Pair], escaped: Bool = false) -> [BytePattern] {
        folders.flatMap { folder in
            let path = Array(folder.old.utf8)
            var spellings = [
                (path, folder.siblings.ofOld),
                (Array(folder.old.replacingOccurrences(of: "/", with: "\\/").utf8), folder.siblings.ofOld),
            ]
            if escaped, shellEscaped(path) != path {
                spellings.append((shellEscaped(path), folder.siblings.ofOld.map(shellEscaped)))
            }
            return spellings.map { spelling, siblings in
                BytePattern(old: spelling, new: spelling, siblings: .init(ofOld: siblings, ofNew: siblings))
            }
        }
    }

    /// A path as file lists and dependency files write it, and the shell reads it: with a
    /// backslash before each space.
    static func shellEscaped(_ path: [UInt8]) -> [UInt8] {
        path.flatMap { $0 == UInt8(ascii: " ") ? [UInt8(ascii: "\\"), $0] : [$0] }
    }

    /// The folders above two worktrees that differ while everything below them has the same name:
    /// `/pool/a/App` and `/pool/b/App` give `/pool/a` → `/pool/b`. Some build systems name such a
    /// folder on its own, e.g. `swift build` as the working directory of its compile tasks.
    static func ancestorPairs(oldWorktree: String, newWorktree: String) -> [Pair] {
        var old = oldWorktree.split(separator: "/"), new = newWorktree.split(separator: "/")
        var result: [Pair] = []
        while let oldLast = old.popLast(), let newLast = new.popLast(), oldLast == newLast, old != new {
            let pair = Pair(old: "/" + old.joined(separator: "/"), new: "/" + new.joined(separator: "/"))
            // As many folders deep, or the spelling JSON writes, "\/" for "/", has another length.
            guard pair.old.utf8.count == pair.new.utf8.count, old.count == new.count else { break }
            result.append(pair)
        }
        return result
    }

    /// A moved folder as it is written relative to a folder above it.
    ///
    /// Clang and the Swift compiler shorten the paths in the file table of debug information:
    /// what a source file's path has in common with the working directory becomes the directory,
    /// the rest the file name. A package that is checked out into `/pool/scratch/a` and compiled
    /// from `/pool/slots/App` is recorded as `scratch/a/checkouts/…` in `/pool`. The absolute path
    /// does not occur then, so the part from the first differing folder on is replaced, where it
    /// starts a string or follows the unchanged folders before it and the string names something
    /// that is in the folder, at its old or at its new place.
    static func relativePattern(for pair: Pair) -> BytePattern? {
        let old = pair.old.split(separator: "/"), new = pair.new.split(separator: "/")
        // With nothing in common but the root the compilers keep the absolute path.
        let first = zip(old, new).prefix { $0 == $1 }.count
        guard first >= 1, first < old.count, first < new.count else { return nil }
        let oldEnd = old[first...].joined(separator: "/") + "/", newEnd = new[first...].joined(separator: "/") + "/"
        guard oldEnd.utf8.count == newEnd.utf8.count else { return nil }
        let beginnings = (1...first).map { Array(old[$0..<first].map { $0 + "/" }.joined().utf8) }
        return BytePattern(
            old: Array(oldEnd.utf8), new: Array(newEnd.utf8),
            context: .relativePath(after: beginnings, inside: [pair.old, pair.new]))
    }

    init(pairs: [Pair], ancestors: [Pair] = [], oldFolder: String? = nil, newFolder: String? = nil) throws {
        var patterns: [BytePattern] = []
        self.ancestors = ancestors
        for pair in ancestors {
            patterns.append(BytePattern(old: Array(pair.old.utf8), new: Array(pair.new.utf8), context: .wholePath))
            let escapedOld = pair.old.replacingOccurrences(of: "/", with: "\\/")
            let escapedNew = pair.new.replacingOccurrences(of: "/", with: "\\/")
            patterns.append(BytePattern(old: Array(escapedOld.utf8), new: Array(escapedNew.utf8), context: .wholePath))
        }
        var identifierPrefix: Pair?
        if let oldFolder, let newFolder, oldFolder != newFolder, oldFolder.utf8.count == newFolder.utf8.count {
            // In binary files a bundle identifier is a length-prefixed value of its own.
            let prefix = Pair(old: oldFolder + ".", new: newFolder + ".")
            patterns.append(
                BytePattern(old: Array(prefix.old.utf8), new: Array(prefix.new.utf8), context: .startOfPackedValue))
            identifierPrefix = prefix
        }
        self.identifierPrefix = identifierPrefix
        for pair in pairs where pair.old != pair.new {
            guard pair.old.utf8.count == pair.new.utf8.count else {
                throw PorterError(
                    """
                    Paths must have the same length in bytes, because they are patched inside binary files:
                      \(pair.old) (\(pair.old.utf8.count))
                      \(pair.new) (\(pair.new.utf8.count))
                    """)
            }
            // JSONEncoder writes "/" as "\/", so the same path also occurs in that spelling.
            let escapedOld = pair.old.replacingOccurrences(of: "/", with: "\\/")
            let escapedNew = pair.new.replacingOccurrences(of: "/", with: "\\/")
            guard escapedOld.utf8.count == escapedNew.utf8.count else {
                throw PorterError(
                    """
                    Paths must have as many "/" as each other, because JSON writes them as "\\/" and the \
                    longer spelling cannot be patched inside binary files:
                      \(pair.old) (\(pair.old.utf8.filter { $0 == UInt8(ascii: "/") }.count))
                      \(pair.new) (\(pair.new.utf8.filter { $0 == UInt8(ascii: "/") }.count))
                    """)
            }
            patterns.append(
                BytePattern(old: Array(pair.old.utf8), new: Array(pair.new.utf8), siblings: pair.siblings))
            patterns.append(
                BytePattern(old: Array(escapedOld.utf8), new: Array(escapedNew.utf8), siblings: pair.siblings))
        }
        if let pattern = patterns.first(where: { $0.old.count != $0.new.count }) {
            throw PorterError(
                """
                Replacements must have the same length in bytes, because they are patched inside binary files:
                  \(String(decoding: pattern.old, as: UTF8.self)) (\(pattern.old.count))
                  \(String(decoding: pattern.new, as: UTF8.self)) (\(pattern.new.count))
                """)
        }
        // File lists and dependency files write a space in a path as "\ ". A distinctive folder
        // name turns that spelling into the new one as well; otherwise it gets a search of its own.
        var escapedPatterns: [BytePattern] = []
        for pair in pairs where pair.old != pair.new && pair.old.hasPrefix("/") {
            let old = Self.shellEscaped(Array(pair.old.utf8)), new = Self.shellEscaped(Array(pair.new.utf8))
            guard old.count == new.count else {
                func spaces(_ path: String) -> Int { path.utf8.filter { $0 == UInt8(ascii: " ") }.count }
                throw PorterError(
                    """
                    Paths must have as many spaces as each other, because file lists and dependency files \
                    write a space as "\\ " and the longer spelling cannot be patched inside binary files:
                      \(pair.old) (\(spaces(pair.old)))
                      \(pair.new) (\(spaces(pair.new)))
                    """)
            }
            guard old.count > pair.old.utf8.count else { continue }
            var probe = old
            for other in patterns where other.context == .anywhere { other.apply(to: &probe) }
            guard probe != new else { continue }
            escapedPatterns.append(
                BytePattern(
                    old: old, new: new,
                    siblings: .init(
                        ofOld: pair.siblings.ofOld.map(Self.shellEscaped),
                        ofNew: pair.siblings.ofNew.map(Self.shellEscaped))))
        }
        self.escapedPatterns = escapedPatterns
        patterns += escapedPatterns
        // After the others: a spelling that the patterns so far already turn into the new one,
        // as a distinctive folder name does, needs no search of its own.
        var relativePatterns: [BytePattern] = []
        for pair in pairs where pair.old != pair.new && pair.old.hasPrefix("/") {
            guard let pattern = Self.relativePattern(for: pair) else { continue }
            var probe = pattern.old
            for other in patterns where other.context == .anywhere { other.apply(to: &probe) }
            if probe != pattern.new, !relativePatterns.contains(where: { $0.old == pattern.old }) {
                relativePatterns.append(pattern)
            }
        }
        self.relativePatterns = relativePatterns
        patterns += relativePatterns
        self.pairs = pairs
        stringPatterns = pairs.filter { $0.old != $0.new }
            .map { BytePattern(old: Array($0.old.utf8), new: Array($0.new.utf8), siblings: $0.siblings) }
            .sorted { $0.old.count > $1.old.count }
        identifierBytes = identifierPrefix.map { (from: Array($0.old.utf8), to: Array($0.new.utf8)) }
        self.patterns = patterns.sorted { $0.old.count > $1.old.count }
    }

    func replacing(in string: String) -> String { replacing(in: string, reversed: false) }

    /// The inverse of `replacing(in:)`.
    func reversing(in string: String) -> String { replacing(in: string, reversed: true) }

    /// Replaces on the UTF-8 bytes, because this runs once per argument of every task of a build.
    private func replacing(in string: String, reversed: Bool) -> String {
        var bytes = Array(string.utf8)
        var changed = false
        for pattern in stringPatterns where pattern.apply(to: &bytes, reversed: reversed) > 0 { changed = true }
        if let prefix = identifierBytes {
            let (from, to) = reversed ? (prefix.to, prefix.from) : (prefix.from, prefix.to)
            if bytes.starts(with: from) {
                bytes.replaceSubrange(0..<from.count, with: to)
                changed = true
            }
        }
        if !ancestors.isEmpty {
            for pattern in patterns where pattern.context == .wholePath {
                let before = bytes
                pattern.apply(to: &bytes, reversed: reversed)
                if bytes != before { changed = true }
            }
        }
        if hashes.apply(to: &bytes, reversed: reversed) > 0 { changed = true }
        for pattern in taskHashes + folderNumbers where pattern.apply(to: &bytes, reversed: reversed) > 0 {
            changed = true
        }
        for folder in resizedFolders where folder.apply(to: &bytes, reversed: reversed) > 0 { changed = true }
        return changed ? String(decoding: bytes, as: UTF8.self) : string
    }
}

extension PathMapping {
    /// The inverse replacement on raw bytes, as far as it keeps their length.
    func reversing(_ bytes: [UInt8]) -> [UInt8] {
        var result = bytes
        for pattern in patterns { pattern.apply(to: &result, reversed: true) }
        hashes.apply(to: &result, reversed: true)
        for pattern in taskHashes + folderNumbers { pattern.apply(to: &result, reversed: true) }
        return result
    }

    /// The inverse replacement on the bytes of one value, which may change their number.
    func reversing(value bytes: [UInt8]) -> [UInt8] {
        var result = reversing(bytes)
        for folder in resizedFolders { folder.apply(to: &result, reversed: true) }
        return result
    }
}

/// Resolves a path to its canonical absolute form without a trailing slash.
func canonicalPath(_ path: String) -> String {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    guard let resolved = realpath(url.path, nil) else { return url.path }
    defer { free(resolved) }
    return String(cString: resolved)
}
