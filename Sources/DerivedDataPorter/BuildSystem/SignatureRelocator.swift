import Foundation

/// Recomputes the llbuild rule signatures that depend on the moved paths.
///
/// Every formula is first evaluated for the old paths and has to reproduce the signature stored in
/// the database. Only then is the same formula evaluated for the new paths and written back.
enum SignatureRelocator {
    struct Outcome {
        var rewritten = 0
        /// Rules whose stored signature no formula reproduces, by tool; they re-run on the next build.
        var unexplained: [String: Int] = [:]
        mutating func add(_ other: Outcome) {
            rewritten += other.rewritten
            unexplained.merge(other.unexplained, uniquingKeysWith: +)
        }
    }

    /// `buildData` is the already patched `XCBuildData` directory.
    static func relocate(
        buildData: String, mapping: PathMapping, scheduling: RelocationPriority? = nil
    ) throws -> Outcome {
        let databasePath = buildData + "/build.db"
        guard FileManager.default.fileExists(atPath: databasePath) else { return Outcome() }
        var info = stat()
        lstat(databasePath, &info)
        let database = try BuildDatabase(path: databasePath)
        let stored = try database.signatures()
        var updates: [String: UInt64] = [:]
        var toolOfRule: [String: String] = [:]
        // The nodes some plan in the folder produces or reads. The database also keeps nodes of
        // earlier states of the project, such as the object file of a source file that was
        // removed. Once the last plan that knew such a node is gone, nothing compares its
        // signature any more, and nothing can explain it.
        var nodesInPlans: Set<String> = []

        let entries = try FileManager.default.contentsOfDirectory(atPath: buildData).filter {
            $0.hasSuffix(".xcbuilddata")
        }
        for entry in entries {
            let directory = buildData + "/" + entry
            guard FileManager.default.fileExists(atPath: directory + "/manifest.json") else { continue }
            let new = try BuildManifest(contentsOf: directory + "/manifest.json")
            nodesInPlans.formUnion(new.producers.keys)
            for command in new.commands { nodesInPlans.formUnion(command.inputs) }
            let old = new.mapped { mapping.reversing(in: $0) }
            let store = try? TaskStore(contentsOf: directory + "/task-store.msgpack")

            // Each signature is computed on its own, all of them at once; they are taken in order,
            // where the first command of a rule that explains its signature wins.
            let known = updates
            let computed = Slots<UInt64>(count: new.commands.count)
            ScanPool.perform(iterations: new.commands.count, scheduling: scheduling) { index in
                let newCommand = new.commands[index]
                let key = "C" + newCommand.name
                guard let actual = stored[key], known[key] == nil else { return }
                let tasks = (store?.byDescription[newCommand.description] ?? []).compactMap { store?.tasks[$0] }
                if let signature = commandSignature(
                    old: old.commands[index], new: newCommand, stored: actual, tasks: tasks, store: store,
                    mapping: mapping)
                {
                    computed.set(index, signature)
                }
            }
            for (newCommand, signature) in zip(new.commands, computed.all) {
                let key = "C" + newCommand.name
                guard stored[key] != nil else { continue }
                toolOfRule[key] = newCommand.tool
                if updates[key] == nil { updates[key] = signature }
            }
            let nodes = stored.filter { $0.key.hasPrefix("N") && updates[$0.key] == nil }.map { $0 }
            let renewed = Slots<UInt64>(count: nodes.count)
            ScanPool.perform(iterations: nodes.count, scheduling: scheduling) { index in
                let (key, actual) = nodes[index]
                let name = String(key.dropFirst())
                guard actual == old.nodeSignature(mapping.reversing(in: name)) else { return }
                renewed.set(index, new.nodeSignature(name))
            }
            for (node, signature) in zip(nodes, renewed.all) where signature != nil { updates[node.key] = signature }
        }

        var outcome = Outcome()
        let changed = updates.filter { stored[$0.key] != $0.value }
        try database.setSignatures(changed)
        outcome.rewritten = changed.count
        for (key, tool) in toolOfRule where updates[key] == nil { outcome.unexplained[tool, default: 0] += 1 }
        for key in stored.keys
        where key.hasPrefix("N") && updates[key] == nil && nodesInPlans.contains(String(key.dropFirst())) {
            outcome.unexplained["(node)", default: 0] += 1
        }
        var times = [info.st_atimespec, info.st_mtimespec]
        utimensat(AT_FDCWD, databasePath, &times, 0)
        return outcome
    }

    /// The ways a task's arguments may have been reduced before they were signed: not at all, or
    /// without the arguments that cannot change the output of the Swift or of the C compiler.
    private static let argumentFilters: [@Sendable ([[UInt8]]) -> [[UInt8]]] = [
        { $0 }, TaskSignature.withoutOutputAgnosticArguments, TaskSignature.withoutClangOutputAgnosticArguments,
    ]

    /// The signature for the new paths, or nil if the stored one cannot be explained.
    private static func commandSignature(
        old: BuildManifest.Command, new: BuildManifest.Command, stored: UInt64,
        tasks: [TaskStore.Task], store: TaskStore?, mapping: PathMapping
    ) -> UInt64? {
        let oldBase = old.externalSignature(), newBase = new.externalSignature()

        // llbuild's own tools (phony, mkdir): nothing but names.
        if stored == oldBase { return newBase }

        // Tools without an override (stale-file-removal): the name alone.
        if stored == LLVMHash.combine(0, Array(old.name.utf8)) { return LLVMHash.combine(0, Array(new.name.utf8)) }

        // Spawned processes: Swift Build's MD5 over arguments, environment and dependency info.
        // The manifest's own `signature` is not compared: a relocation signs the database for the
        // new paths but leaves the manifest's MD5 of the old ones, so a folder that was relocated
        // before has a database that the manifest no longer describes.
        if old.signature != nil {
            // The compiler specifications sign a command line without the arguments that cannot change the output.
            for filter in argumentFilters {
                for additional in [[]] + tasks.map(\.additionalSignatureData) {
                    func digest(_ command: BuildManifest.Command, _ extra: [UInt8]) -> [UInt8] {
                        let arguments = filter(command.arguments.map { Array($0.utf8) })
                        return TaskSignature.shell(
                            arguments: arguments.map { String(decoding: $0, as: UTF8.self) },
                            environment: command.environment,
                            dependencyPaths: command.dependencyPaths, dependencyStyle: command.dependencyStyle,
                            canSafelyInterrupt: command.canSafelyInterrupt, additional: extra)
                    }
                    let oldDigest = digest(old, mapping.reversing(value: additional))
                    if stored == LLVMHash.combine(oldBase, oldDigest) {
                        return LLVMHash.combine(newBase, digest(new, additional))
                    }
                }
            }
            return nil
        }

        // In-process tasks: Swift Build's MD5 over the action's hash, arguments and environment.
        guard let store else { return nil }
        for task in tasks {
            guard let action = task.action, let hashes = actionHashes(action: action, store: store, mapping: mapping)
            else { continue }
            for filter in argumentFilters {
                func digest(reversed: Bool) -> [UInt8] {
                    func spell(_ bytes: [UInt8]) -> [UInt8] { reversed ? mapping.reversing(value: bytes) : bytes }
                    let arguments = filter(task.arguments)
                    return TaskSignature.inProcess(
                        actionHash: reversed ? hashes.old : hashes.new, arguments: arguments.map(spell),
                        environment: task.environment.map { (key: spell($0.key), value: spell($0.value)) },
                        additional: spell(task.additionalSignatureData))
                }
                let oldDigest = digest(reversed: true)
                // The entitlements task adds what the build is for to its signature.
                for purpose in purposes where stored == LLVMHash.combine(oldBase, oldDigest + purpose) {
                    return LLVMHash.combine(newBase, digest(reversed: false) + purpose)
                }
            }
        }
        return nil
    }

    /// What a build request can say the build is for, as Swift Build spells it in a signature.
    private static let purposes: [[UInt8]] = ["", "<nil>", "launch", "test", "profile", "archive"].map {
        Array($0.utf8)
    }

    /// The hash a task action stores of its own serialization, for the old and for the new paths.
    private static func actionHashes(action: PackNode, store: TaskStore, mapping: PathMapping) -> (
        old: [UInt8], new: [UInt8]
    )? {
        guard let hashNode = TaskStore.storedActionHash(in: action), let storedHash = hashNode.bytes else { return nil }
        let newPayload = Array(store.data[action.range])
        let oldPayload = mapping.reversing(newPayload)
        // Nothing in the action mentions a moved path.
        if newPayload == oldPayload { return (storedHash, storedHash) }

        let offset = action.range.lowerBound
        let hashRange = (hashNode.range.lowerBound - offset)..<(hashNode.range.upperBound - offset)
        let attachmentMarker = Array(".xcbuilddata/attachments/".utf8)

        // Both hashes are computed rather than the old one taken from the store: the stored hash is
        // that of the paths the folder was built at, but after an earlier relocation the database is
        // signed for the paths of that relocation. The caller compares the result with the database.

        // Default: MD5 of the serialization while the hash field is still empty.
        func withoutHash(_ payload: [UInt8]) -> [UInt8] {
            Array(payload[..<hashRange.lowerBound]) + [0xc0] + Array(payload[hashRange.upperBound...])
        }
        let fields = action.elements
        guard fields.count > 1, let attachment = fields[1].bytes, attachment.contains(attachmentMarker) else {
            // An attachment path contains the build description's ID, which only Swift Build can compute.
            guard !newPayload.contains(attachmentMarker) else { return nil }
            return (md5Hex(withoutHash(oldPayload)), md5Hex(withoutHash(newPayload)))
        }

        // write-file: the input attachment counts by its name only, which is the MD5 of its contents.
        let fieldRange = (fields[1].range.lowerBound - offset)..<(fields[1].range.upperBound - offset)
        func withName(_ payload: [UInt8], _ name: [UInt8]) -> [UInt8] {
            let replaced =
                Array(payload[..<fieldRange.lowerBound]) + [0xd9, UInt8(name.count)] + name
                + Array(payload[fieldRange.upperBound...])
            let shift = replaced.count - payload.count
            return Array(replaced[..<(hashRange.lowerBound + shift)]) + [0xc0]
                + Array(replaced[(hashRange.upperBound + shift)...])
        }
        let attachmentPath = String(decoding: attachment, as: UTF8.self)
        // An earlier relocation patched the attachment but kept its name, so the name in the path
        // need not be the MD5 of the contents; the contents count.
        guard (attachmentPath as NSString).lastPathComponent.utf8.count == 32,
            let contents = FileManager.default.contents(atPath: attachmentPath).map({ [UInt8]($0) })
        else { return nil }
        return (
            md5Hex(withName(oldPayload, md5Hex(mapping.reversing(contents)))),
            md5Hex(withName(newPayload, md5Hex(contents)))
        )
    }
}
