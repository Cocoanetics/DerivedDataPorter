import Foundation

/// The precompiled modules that a precompiled Clang module was built against, by its own record.
///
/// The compiler compares the size of each with the one recorded, and refuses a file that has another
/// ("module file … is out of date and needs to be rebuilt"). A folder in which modules do not match
/// does not build, and the driver, which goes by times, does not see it.
struct ModuleImports {
    /// The sizes recorded for the imported modules, by module name.
    let sizes: [String: Int]
    /// The size of the module's own file.
    let size: Int

    /// The version of Clang's `ASTBitCodes.h` whose records are known.
    private static let knownVersion: [UInt64] = [34, 0]

    /// Nil for a file that is no precompiled module, or one of another version of the compiler.
    init?(ofModuleAt path: String) {
        guard let start = Self.start(ofModuleAt: path),
            let found = try? withMappedFile(at: path, { try Self.read($0, from: start) }) ?? nil
        else { return nil }
        self = found
    }

    private init(sizes: [String: Int], size: Int) {
        self.sizes = sizes
        self.size = size
    }

    private static func read(_ bytes: UnsafeRawBufferPointer, from start: Int) throws -> ModuleImports? {
        guard start + 4 <= bytes.count, bytes[start..<start + 4].elementsEqual("CPCH".utf8) else { return nil }
        let control = 15, metadata = 1, imported = 2, signatureLength = 20
        var sizes: [String: Int] = [:]
        var isKnown = false
        let module = UnsafeRawBufferPointer(rebasing: bytes[start...])
        var reader = BitstreamReader(module, start: 4)
        try reader.walk(entering: [control]) { record in
            switch record.code {
            case metadata: isKnown = Array(record.values.prefix(2)) == knownVersion
            case imported:
                // The kind, a source location, the length of the name, whether it is a C++20 module,
                // the size and the time of the file. The name, a signature and the path are the blob.
                guard isKnown, record.values.count >= 6, let blob = record.blob,
                    let length = Int(exactly: record.values[2]), let size = Int(exactly: record.values[4]),
                    length + signatureLength <= blob.range.count
                else { throw BitstreamReader.Malformed() }
                let name = module[blob.range.lowerBound..<blob.range.lowerBound + length]
                sizes[String(decoding: name, as: UTF8.self)] = size
            default: break
            }
            return true
        }
        return isKnown ? ModuleImports(sizes: sizes, size: bytes.count) : nil
    }

    /// Where in the file the module begins: in a section of an object file, or at its start.
    private static func start(ofModuleAt path: String) -> Int? {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard let image = MachOFile.images(descriptor: descriptor).first else { return 0 }
        return MachOFile.sections(descriptor: descriptor, image: image)
            .first { $0.name == "__clangast" }?.range.lowerBound
    }

    /// Whether the compiler takes the precompiled modules of a target's map together: each is one
    /// of `imports`, by path, and has the size that every other one of them recorded for it.
    static func match(_ paths: [String: String], imports: [String: ModuleImports]) -> Bool {
        paths.values.allSatisfy { path in
            guard let module = imports[path] else { return false }
            return module.sizes.allSatisfy { name, size in
                paths[name].flatMap { imports[$0] }?.size == size
            }
        }
    }
}

extension ModuleRelocator {
    /// What the precompiled modules of some maps were built against, by path.
    static func moduleImports(of maps: [OldMap], scheduling: RelocationPriority?) -> [String: ModuleImports] {
        let paths = Array(maps.reduce(into: Set<String>()) { $0.formUnion($1.clangPaths.values) })
        let found = Slots<ModuleImports>(count: paths.count)
        ScanPool.concurrentPerform(iterations: paths.count, scheduling: scheduling) { index in
            if let imports = ModuleImports(ofModuleAt: paths[index]) { found.set(index, imports) }
        }
        return zip(paths, found.all).reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
}
