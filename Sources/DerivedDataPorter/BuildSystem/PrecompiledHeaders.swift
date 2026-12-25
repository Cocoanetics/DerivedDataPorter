import Foundation

/// The folders that precompiled prefix headers are kept in.
///
/// A target with a prefix header (`GCC_PREFIX_HEADER`) has it precompiled once for every set of
/// compiler options, into `<SHARED_PRECOMPS_DIR>/SharedPrecompiledHeaders/<number>/<header>.gch`.
/// The number is a hash of the compiler's command line up to the header, of the header's path and
/// of the SDK's build number. The command line names the checkout and the build folder, so in a
/// moved folder Swift Build asks for the header under another number, finds none, precompiles it
/// and compiles every file that includes it.
///
/// The number is computed again from a task that compiles with the header, as the task store has
/// it. Only if that gives the number the folder has is the same done with the new paths.
enum PrecompiledHeaders {
    /// One folder and the number it gets.
    struct Folder: Sendable {
        /// `…/SharedPrecompiledHeaders` at its new place.
        let parent: String
        let oldNumber: String
        let newNumber: String

        var keepsLength: Bool { oldNumber.utf8.count == newNumber.utf8.count }
    }

    struct Outcome: Sendable {
        var renamed = 0
        /// Of those, the folders whose number has another length now.
        var resized = 0
        /// Folders whose number the formula does not reproduce; their headers are precompiled again.
        var unexplained = 0
        var notes: [String] = []
    }

    static let folderName = "SharedPrecompiledHeaders"

    /// The folders the plans below the `XCBuildData` directories name, each with its number for
    /// the new paths, and how many numbers could not be reproduced. The directories are not
    /// patched yet: the command lines in them are the ones the folders were numbered for.
    static func folders(buildData: [String], mapping: PathMapping) -> (folders: [Folder], unexplained: Int) {
        let marker = Array(("/" + folderName + "/").utf8)
        var seen: Set<String> = []
        var newNumbers: [String: String] = [:]
        var sdkVersions: [String: String?] = [:]
        for store in buildData.flatMap(descriptions(in:)).map({ $0 + "/task-store.msgpack" }) {
            // Few projects have a prefix header, and a task store is large.
            guard FileManager.default.fileExists(atPath: store),
                (try? FilePatcher.matches(of: [BytePattern(old: marker, new: marker)], inFileAt: store))?.isEmpty
                    == false,
                let tasks = try? TaskStore(contentsOf: store).tasks
            else { continue }
            // `ProcessPCH <precompiled file> <header> …`
            var headers: [String: String] = [:]
            for task in tasks where task.ruleInfo.count > 2 && task.ruleInfo[0].hasPrefix("ProcessPCH") {
                headers[task.ruleInfo[1]] = task.ruleInfo[2]
            }
            for task in tasks where task.ruleInfo.first == "CompileC" {
                let arguments = task.arguments.map { String(decoding: $0, as: UTF8.self) }
                for index in arguments.indices.dropLast() where arguments[index] == "-include" {
                    // The header is included by the name of the precompiled file without its suffix.
                    let included = arguments[index + 1]
                    let folder = (included as NSString).deletingLastPathComponent
                    let number = (folder as NSString).lastPathComponent
                    guard ((folder as NSString).deletingLastPathComponent as NSString).lastPathComponent == folderName,
                        !number.isEmpty, number.utf8.allSatisfy(isDigit)
                    else { continue }
                    seen.insert(folder)
                    guard newNumbers[folder] == nil, let header = headers[included + ".gch"] else { continue }
                    let before = Array(arguments[..<index])
                    let version = sdkVersion(for: before, known: &sdkVersions)
                    // Without a build number of the SDK nothing is added for it.
                    for version in version == nil ? [nil] : [version, nil] {
                        guard String(hash(of: sharingText(before, header: header, sdkVersion: version))) == number
                        else { continue }
                        let text = sharingText(
                            before.map(mapping.replacing(in:)), header: mapping.replacing(in: header),
                            sdkVersion: version)
                        newNumbers[folder] = String(hash(of: text))
                        break
                    }
                }
            }
        }
        let folders = newNumbers.sorted { $0.key < $1.key }.compactMap { folder, newNumber -> Folder? in
            let oldNumber = (folder as NSString).lastPathComponent
            guard oldNumber != newNumber else { return nil }
            return Folder(
                parent: mapping.replacing(in: (folder as NSString).deletingLastPathComponent),
                oldNumber: oldNumber, newNumber: newNumber)
        }
        return (folders, seen.subtracting(newNumbers.keys).count)
    }

    /// Renames the folders that exist. A number of another length cannot be written into every
    /// file that names the folder, so such a folder is found under its old number as well, by a
    /// link. Returns the folders that were renamed.
    static func rename(_ folders: [Folder], outcome: inout Outcome) -> [Folder] {
        folders.filter { folder in
            let old = folder.parent + "/" + folder.oldNumber, new = folder.parent + "/" + folder.newNumber
            var info = stat()
            guard lstat(old, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
            // In a folder that was at this place before, the number is there already: as a link that a
            // later relocation left, or with a header from before the last build.
            try? FileManager.default.removeItem(atPath: new)
            guard Darwin.rename(old, new) == 0 else {
                outcome.notes.append("Cannot rename \(old) to \(folder.newNumber); its header is precompiled again.")
                return false
            }
            // An earlier relocation may have left a link to this folder.
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.parent)) ?? [] {
                let link = folder.parent + "/" + name
                guard (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == folder.oldNumber else {
                    continue
                }
                unlink(link)
                symlink(folder.newNumber, link)
            }
            outcome.renamed += 1
            if !folder.keepsLength {
                symlink(folder.newNumber, old)
                outcome.resized += 1
            }
            return true
        }
    }

    /// What replaces the numbers: as bytes anywhere where the length stays, and only where a
    /// length may change otherwise. Each in the plain and in the JSON spelling of a path.
    static func replacements(for folders: [Folder]) -> (patterns: [BytePattern], resized: [PathMapping.Resizing]) {
        var patterns: [BytePattern] = []
        var resized: [PathMapping.Resizing] = []
        for folder in folders {
            for separator in ["/", "\\/"] {
                let old = Array((separator + folderName + separator + folder.oldNumber).utf8)
                let new = Array((separator + folderName + separator + folder.newNumber).utf8)
                if folder.keepsLength {
                    patterns.append(BytePattern(old: old, new: new))
                } else {
                    resized.append(PathMapping.Resizing(old: old, new: new))
                }
            }
        }
        return (patterns, resized)
    }

    /// Writes the numbers that got another length into the records the next build is compared
    /// with: the names of llbuild's rules, the files it knows as outputs of a target, and the plan
    /// the signatures are computed from. `buildData` is the patched `XCBuildData` directory.
    /// Whatever else names such a folder keeps the old number and finds it by the link.
    static func rewrite(buildData: String, mapping: PathMapping) -> [String] {
        let resized = mapping.resizedFolders
        guard !resized.isEmpty else { return [] }
        var notes: [String] = []
        func replace(_ bytes: inout [UInt8]) -> Int { resized.reduce(0) { $0 + $1.apply(to: &bytes) } }
        func contains(_ path: String) -> Bool {
            let needles = resized.map { BytePattern(old: $0.old, new: $0.old) }
            return (try? FilePatcher.matches(of: needles, inFileAt: path))?.isEmpty == false
        }

        for description in descriptions(in: buildData) {
            for file in ["manifest.json", "task-store.msgpack", "description.msgpack"] {
                let path = description + "/" + file
                guard FileManager.default.fileExists(atPath: path), contains(path),
                    let data = FileManager.default.contents(atPath: path)
                else { continue }
                do {
                    var bytes = [UInt8](data)
                    if file.hasSuffix(".json") {
                        guard replace(&bytes) > 0 else { continue }
                    } else {
                        guard let rewritten = try PackNode.replacing(in: bytes, finding: resized.map(\.old), replace)
                        else { continue }
                        bytes = rewritten
                    }
                    try FilePatcher.replaceContents(ofFileAt: path, with: bytes)
                } catch {
                    notes.append("\(path) keeps the old number of a precompiled header's folder: \(error)")
                }
            }
        }

        let database = buildData + "/build.db"
        if FileManager.default.fileExists(atPath: database) {
            var info = stat()
            lstat(database, &info)
            do {
                let skipped = try BuildDatabase(path: database).replaceResizing(finding: resized.map(\.old), replace)
                if skipped > 0 {
                    notes.append(
                        "\(skipped) values in \(database) keep the old number of a precompiled header's folder.")
                }
            } catch {
                notes.append("\(error)")
            }
            var times = [info.st_atimespec, info.st_mtimespec]
            utimensat(AT_FDCWD, database, &times, 0)
        }
        return notes
    }

    private static func descriptions(in buildData: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: buildData)) ?? [])
            .filter { $0.hasSuffix(".xcbuilddata") }.sorted().map { buildData + "/" + $0 }
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }

    /// Swift Build's `sharedPrecompiledHeaderSharingIdentifier`.
    private static func hash(of text: String) -> UInt64 {
        text.utf8.reduce(UInt64(0)) { $0 &* 13 &+ UInt64($1) }
    }

    /// What the number is a hash of: the command line as far as it stood when the header was
    /// added, without the arguments that do not matter to a precompiled header, then the header
    /// and the SDK's build number.
    private static func sharingText(_ arguments: [String], header: String, sdkVersion: String?) -> String {
        var line = arguments.filter { argument in
            !neutralArguments.contains(argument) && !neutralPrefixes.contains { argument.hasPrefix($0) }
        }
        line.append(header)
        if let index = line.firstIndex(of: "-index-store-path") {
            line.remove(at: index)
            if index < line.endIndex { line.remove(at: index) }
        }
        if let sdkVersion, !sdkVersion.isEmpty { line.append("SDK_PRODUCT_BUILD_VERSION=" + sdkVersion) }
        return line.joined(separator: "|")
    }

    /// `PatternsOfFlagsNotAffectingPrecomps` of the Clang specification: the exact ones…
    private static let neutralArguments: Set<String> = [
        "-v", "-###", "-H", "-time", "-save-temps", "-w", "-fdiagnostics-show-note-include-stack",
        "-fcolor-diagnostics", "-fno-color-diagnostics", "-fvectorize", "-flto", "-fstrict-aliasing",
        "-fno-strict-aliasing", "-fmodules-autolink", "-fmodules-validate-once-per-build-session",
    ]
    /// …and the ones that end in `*`.
    private static let neutralPrefixes = [
        "-W", "-fmacro-backtrace-limit", "-fmessage-length", "-fmodules-prune-interval", "-fmodules-prune-after",
        "-fbuild-session-timestamp",
    ]

    /// `ProductBuildVersion` of the SDK the command line names.
    private static func sdkVersion(for arguments: [String], known: inout [String: String?]) -> String? {
        guard let index = arguments.firstIndex(of: "-isysroot"), index + 1 < arguments.count else { return nil }
        let sdk = arguments[index + 1]
        if let version = known[sdk] { return version }
        let file = sdk + "/System/Library/CoreServices/SystemVersion.plist"
        let version = NSDictionary(contentsOfFile: file)?["ProductBuildVersion"] as? String
        known[sdk] = .some(version)
        return version
    }
}
