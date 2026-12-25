import Foundation

/// The files of a build folder that the module step changes, and what llbuild records of them:
/// precompiled modules under their new names, and modules written in place of the old ones.
extension ModuleRelocator {
    /// What llbuild remembers of a file: size and modification time, as it stores them.
    static func record(size: Int, time: timespec) -> [UInt8] {
        [UInt64(size), UInt64(time.tv_sec), UInt64(time.tv_nsec)].flatMap { value in
            (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }
    }

    /// The rules of a build that hold some records of files, all found in one pass over the rules.
    struct RecordHolders {
        /// By record, the rules that hold it.
        private var holders: [[UInt8]: [Int]] = [:]
        /// Records that a rule holds together with a checksum of the file's contents.
        private var checksummed: Set<[UInt8]> = []

        init(
            of records: [[UInt8]], in rules: [(id: Int64, key: [UInt8], value: [UInt8])],
            scheduling: RelocationPriority?
        ) {
            let records = Array(Set(records))
            guard !records.isEmpty else { return }
            let checksumLength = 32
            let found = Slots<[(record: Int, checksummed: Bool)]>(count: rules.count)
            ScanPool.perform(iterations: rules.count, scheduling: scheduling) { index in
                var hits: [(record: Int, checksummed: Bool)] = []
                rules[index].value.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    for (number, record) in records.enumerated() where bytes.count >= record.count {
                        var position = 0
                        while position <= bytes.count - record.count,
                            let hit = memmem(base + position, bytes.count - position, record, record.count)
                        {
                            let end = base.distance(to: hit) + record.count
                            let isChecksummed =
                                end + checksumLength > bytes.count
                                || bytes[end..<end + checksumLength].contains { $0 != 0 }
                            hits.append((number, isChecksummed))
                            position = end
                        }
                    }
                }
                if !hits.isEmpty { found.set(index, hits) }
            }
            for (index, hits) in found.all.enumerated() {
                for hit in hits ?? [] {
                    let record = records[hit.record]
                    if holders[record]?.last != index { holders[record, default: []].append(index) }
                    if hit.checksummed { checksummed.insert(record) }
                }
            }
        }

        /// Whether some rule holds the record, and none holds it together with a checksum of the
        /// file's contents, which could not be corrected.
        func canCorrect(_ record: [UInt8]) -> Bool { holders[record] != nil && !checksummed.contains(record) }

        /// The rules that hold the record, in their order.
        func rules(holding record: [UInt8]) -> [Int] { holders[record] ?? [] }
    }

    /// Gives precompiled modules their new names for plans on any thread, one plan at a time, and
    /// keeps what the listing is to learn of it.
    ///
    /// The maps of the old build say which files its targets were compiled with. Those files get
    /// the new names, whatever has them already. In a folder that was at this place before, that can
    /// be an older file of the same module. The compiler refuses it for a module that was compiled
    /// with the other one, and the driver does not see that coming: it goes by names and times, and
    /// takes the older file for up to date.
    ///
    /// A file keeps its size and its time. The compiler compares the one with what the importers of
    /// the module recorded, the driver the other with the times of the importers.
    final class Renamer: @unchecked Sendable {
        /// A file that old names lead to.
        private final class Module {
            /// Where it was when the step began, and where it is.
            let origin: String
            var path: String
            let stamp: FileStamp
            /// Whether `path` is a new name. The file stays there: a module job may be reading it.
            var hasNewName = false

            init(path: String, stamp: FileStamp) {
                origin = path
                self.path = path
                self.stamp = stamp
            }
        }

        private let lock = NSLock()
        private let root: String
        /// What each old name led to when the step began.
        private var modules: [String: Module] = [:]
        /// The same files by where they are.
        private var places: [String: Module] = [:]
        /// What each new name leads to.
        private var holders: [String: Module] = [:]
        /// Files of the old build that a name led to before another one got it.
        private var displaced: [(name: String, module: Module)] = []
        /// New names whose file is gone.
        private var missing: Set<String> = []
        /// New names that may not lead to what every importer of the module was compiled with.
        private var doubtful: Set<String> = []
        private var links: Set<String> = []
        private var unlinked: Set<String> = []
        private var renames = 0

        /// - Parameter names: The module paths of all old maps. What they lead to is looked up here,
        ///   before the first file moves: the new name of one module can be the old name of another.
        init(root: String, oldNames names: Set<String>) {
            self.root = root
            for name in names {
                guard let (path, stamp) = ModuleRelocator.file(at: name, below: root) else { continue }
                let module = places[path] ?? Module(path: path, stamp: stamp)
                places[path] = module
                modules[name] = module
            }
        }

        /// Listed files that have another name now, by the name they were listed with.
        var moved: [String: String] {
            lock.withLock {
                modules.values.reduce(into: [:]) { result, module in
                    guard module.hasNewName, module.path != module.origin, !unlinked.contains(module.path)
                    else { return }
                    result[module.origin] = module.path
                }
            }
        }
        /// Where a renamed file was, and further new names of one, which are links now.
        var linked: [String] { lock.withLock { links.sorted() } }
        /// New names that `finish` left without a file.
        var removed: Set<String> { lock.withLock { unlinked } }
        /// How many files were renamed.
        var count: Int { lock.withLock { renames } }

        /// Gives what the old names lead to the new names; returns whether every new name has its file.
        func rename(_ pairs: [(old: String, new: String)]) -> Bool {
            // All of them, also after one that fails: the next build uses the others.
            lock.withLock { pairs.filter { !rename($0.old, to: $0.new) }.isEmpty }
        }

        /// Takes note of modules that the compiler refused in a module job, for `finish` to remove.
        /// The next build would end there as well.
        func refuse(_ names: [String]) {
            lock.withLock { doubtful.formUnion(names.filter { $0.hasPrefix(root + "/") }) }
        }

        /// Removes each new name that may not lead to what every importer of the module was compiled
        /// with. The next build compiles a missing module again, and all that import it. Until then
        /// the module jobs of this step use it, so none may run any more.
        func finish() {
            lock.withLock {
                for (name, module) in displaced where !module.hasNewName {
                    if module.path != module.origin { unlink(module.path) }
                    if holders[name].map({ $0.stamp.size != module.stamp.size }) == true { doubtful.insert(name) }
                }
                doubtful.formUnion(missing.filter { holders[$0] == nil })
                for name in doubtful where unlink(name) == 0 {
                    links.remove(name)
                    unlinked.insert(name)
                }
            }
        }

        private func rename(_ old: String, to new: String) -> Bool {
            let module = modules[old]
            if let module, module.path == new {
                module.hasNewName = true
                if holders[new] == nil { holders[new] = module }
                return true
            }
            // A map also has the paths of files that are no compiled modules, such as a package's
            // `module.modulemap`, and of modules outside the build folder, which other builds use too.
            guard new.hasPrefix(root + "/"), ModuleRelocator.areNamesOfOneModule(old, new) else {
                return FileManager.default.fileExists(atPath: new)
            }
            guard let module else {
                missing.insert(new)
                return false
            }
            let left = holders[new] == nil ? ModuleRelocator.file(at: new, below: root) : nil
            var isFree = true
            if let holder = holders[new] {
                // Two targets were compiled with different files, which the compiler tells apart by
                // their size. The newer one is of the last build.
                if holder.stamp.size != module.stamp.size { doubtful.insert(new) }
                if holder.stamp.modified >= module.stamp.modified { return true }
            } else if let other = modules[new] ?? left.flatMap({ places[$0.path] }) {
                // Another target was compiled with this file, which may still get a new name of its own.
                if other !== module {
                    displaced.append((new, other))
                    isFree = other.path != new || setAside(other)
                }
            } else if let left, left.stamp.size != module.stamp.size, left.stamp.modified > module.stamp.modified {
                // What was compiled with this newer file is newer as well than the one that takes its
                // place, so the driver would not compile it again.
                doubtful.insert(new)
            }
            guard isFree, module.hasNewName ? link(new, to: module.path) : move(module, to: new) else {
                doubtful.insert(new)
                return false
            }
            holders[new] = module
            return true
        }

        /// Gives a file its new name in place of whatever has it, and leaves a link under the old one.
        private func move(_ module: Module, to new: String) -> Bool {
            let former = module.path
            // The old name of a file that was set aside belongs to another module.
            guard former == module.origin else { return put(module, at: new) }
            // The link comes first: without its old name the module would be missing wherever that
            // name is still used.
            guard let spare = spareLink(for: former, to: new) else { return false }
            guard put(module, at: new), Darwin.rename(spare, former) == 0 else {
                unlink(spare)
                return false
            }
            links.insert(former)
            return true
        }

        private func put(_ module: Module, at new: String) -> Bool {
            guard Darwin.rename(module.path, new) == 0 else { return false }
            places[module.path] = nil
            places[new] = module
            module.path = new
            module.hasNewName = true
            links.remove(new)
            renames += 1
            return true
        }

        /// Keeps a file under a name that nothing uses, until its own new name is known.
        private func setAside(_ module: Module) -> Bool {
            let spare = Self.spareName(beside: module.path)
            guard Darwin.rename(module.path, spare) == 0 else { return false }
            places[module.path] = nil
            places[spare] = module
            module.path = spare
            return true
        }

        /// Leaves a link in place of whatever has the name.
        private func link(_ name: String, to file: String) -> Bool {
            guard let spare = spareLink(for: name, to: file) else { return false }
            guard Darwin.rename(spare, name) == 0 else {
                unlink(spare)
                return false
            }
            links.insert(name)
            return true
        }

        /// A link that is yet to be renamed to `name`.
        private func spareLink(for name: String, to file: String) -> String? {
            let spare = Self.spareName(beside: name)
            let folder = (name as NSString).deletingLastPathComponent
            let isSibling = (file as NSString).deletingLastPathComponent == folder
            return symlink(isSibling ? (file as NSString).lastPathComponent : file, spare) == 0 ? spare : nil
        }

        private static func spareName(beside path: String) -> String {
            (path as NSString).deletingLastPathComponent + "/.ddporter-" + UUID().uuidString
        }
    }

    /// The file that a path of the build folder leads to. An earlier move left its old name as a link
    /// to the new one, which is a link itself after the next move, and so on. All of these names have
    /// to follow the module: a compiler that builds it again replaces the file, not what a link names.
    static func file(at path: String, below root: String) -> (path: String, stamp: FileStamp)? {
        var path = path
        var passed: Set<String> = []
        // Modules outside the build folder belong to other builds as well.
        while path.hasPrefix(root + "/"), passed.insert(path).inserted {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
                return FileStamp(path: path).map { (path, $0) }
            }
            let folder = (path as NSString).deletingLastPathComponent
            // A link may lead there by `..`; the listing has every path as the tree has it.
            path =
                target.contains("/")
                ? URL(fileURLWithPath: target.hasPrefix("/") ? target : folder + "/" + target).standardized.path
                : folder + "/" + target
        }
        return nil
    }

    /// The precompiled modules that a compiler refused, by what it printed, because a module that
    /// imports them was compiled with another file. The driver goes by times and does not see that.
    /// So once a folder is in this state, no build there gets past it, and every move takes it along.
    static func refusedModules(in output: String) -> [String] {
        output.split(separator: "\n").compactMap { line in
            guard let end = line.range(of: "' is out of date and needs to be rebuilt"),
                let start = line[..<end.lowerBound].range(of: "module file '", options: .backwards)
            else { return nil }
            return String(line[start.upperBound..<end.lowerBound])
        }
    }

    /// Whether two paths are names of one compiled module: they differ at most in their folder and in
    /// the hash that the driver adds, `zlib-<hash>.pcm`.
    static func areNamesOfOneModule(_ first: String, _ second: String) -> Bool {
        func parts(_ path: String) -> (module: Substring, suffix: Substring)? {
            let name = path[(path.lastIndex(of: "/") ?? path.startIndex)...]
            guard let dash = name.lastIndex(of: "-"), let dot = name[dash...].lastIndex(of: "."),
                [".pcm", ".swiftmodule"].contains(name[dot...])
            else { return nil }
            return (name[..<dash], name[dot...])
        }
        guard let first = parts(first), let second = parts(second) else { return false }
        return first == second
    }

    /// Which emitted module goes into each file. Two targets can have byte for byte the same old
    /// module, as a program and the variant its tests import can: each then finds the other's file
    /// as a copy of its own, and the files go to the first of them.
    struct Claims {
        private var modules: [String: [UInt8]] = [:]

        /// Gives `paths` to `module`; or, if another module has one of them already, whether that is
        /// the same module, which then is in place with it.
        mutating func claim(_ paths: [String], for module: [UInt8]) -> Bool? {
            let taken = paths.compactMap { modules[$0] }
            guard taken.isEmpty else { return taken.allSatisfy { $0 == module } }
            for path in paths { modules[path] = module }
            return nil
        }
    }

    /// Every Swift module file of a listing, by size.
    static func moduleFiles(in listing: TreeListing) -> [Int: [String]] {
        var result: [Int: [String]] = [:]
        for file in listing.files where file.hasSuffix(".swiftmodule") {
            var info = stat()
            if lstat(file, &info) == 0 { result[Int(info.st_size), default: []].append(file) }
        }
        return result
    }

    /// Replaces a file's contents and keeps its inode, permissions and times.
    static func overwrite(_ path: String, with bytes: [UInt8]) -> Bool {
        var info = stat()
        let descriptor = open(path, O_WRONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard fstat(descriptor, &info) == 0 else { return false }
        var written = 0
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return pwrite(descriptor, base + written, buffer.count - written, off_t(written))
            }
            guard count > 0 else { return false }
            written += count
        }
        var times = [info.st_atimespec, info.st_mtimespec]
        return ftruncate(descriptor, off_t(bytes.count)) == 0 && futimens(descriptor, &times) == 0
    }
}
