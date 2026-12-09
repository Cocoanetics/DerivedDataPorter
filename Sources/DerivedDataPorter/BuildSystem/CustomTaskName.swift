import Foundation

/// A build command of a package plugin becomes a task whose name ends in a hash:
/// `CustomTask <what it says it does> <32 hex digits>`. The hash is the MD5 of the command line,
/// the environment, the working directory and the paths of the files the command reads and
/// writes. In a moved folder the build system gives the task another name. llbuild has no result
/// under that name, runs the command, and what the command writes is compiled again.
///
/// The hash is recomputed from the task's entry in llbuild's manifest, and replaced in the
/// manifest, in the task store and in the names of the build database.
enum CustomTaskName {
    struct Outcome {
        var renamed = 0
        /// Tasks whose hash the formula does not reproduce; their commands run again.
        var unexplained = 0
        mutating func add(_ other: Outcome) {
            renamed += other.renamed
            unexplained += other.unexplained
        }
    }

    /// `buildData` is the already patched `XCBuildData` directory. Returns the old and new hashes
    /// as well, for those who have to tell the old name of a task from its new one.
    static func relocate(buildData: String, mapping: PathMapping) throws -> (hashes: [BytePattern], outcome: Outcome) {
        var outcome = Outcome()
        var newHashes: [String: String] = [:]
        let descriptions = ((try? FileManager.default.contentsOfDirectory(atPath: buildData)) ?? [])
            .filter { $0.hasSuffix(".xcbuilddata") }.sorted().map { buildData + "/" + $0 }
        let marker = Array("CustomTask ".utf8)
        for description in descriptions {
            let manifest = description + "/manifest.json"
            // Most builds have no such task, and their manifests are large.
            guard FileManager.default.fileExists(atPath: manifest),
                try !FilePatcher.matches(of: [BytePattern(old: marker, new: marker)], inFileAt: manifest).isEmpty
            else { continue }
            for command in try BuildManifest(contentsOf: manifest).commands {
                guard command.tool == "shell", command.description.hasPrefix("CustomTask "),
                    let stored = command.description.split(separator: " ").last.map(String.init),
                    stored.utf8.count == 32, stored.allSatisfy(\.isHexDigit), newHashes[stored] == nil
                else { continue }
                // The manifest is patched, the hash in it is not: for the old paths it has to come out.
                guard hash(of: command.mapped { mapping.reversing(in: $0) }) == stored else {
                    outcome.unexplained += 1
                    continue
                }
                newHashes[stored] = hash(of: command)
            }
        }
        let hashes = newHashes.filter { $0.key != $0.value }.sorted { $0.key < $1.key }.map {
            BytePattern(old: Array($0.key.utf8), new: Array($0.value.utf8))
        }
        outcome.renamed = hashes.count
        guard !hashes.isEmpty else { return ([], outcome) }

        for description in descriptions {
            for file in ["manifest.json", "task-store.msgpack", "description.msgpack"]
            where FileManager.default.fileExists(atPath: description + "/" + file) {
                try FilePatcher.patch(fileAt: description + "/" + file, patterns: hashes)
            }
        }
        if FileManager.default.fileExists(atPath: buildData + "/build.db") {
            _ = try SQLitePatcher.patch(databaseAt: buildData + "/build.db", patterns: hashes)
        }
        return (hashes, outcome)
    }

    /// Swift Build's `CustomTaskProducer`: every part ends with a number of eight bytes, 0 after
    /// an element and 1 after a group.
    private static func hash(of command: BuildManifest.Command) -> String {
        let afterElement = [UInt8](repeating: 0, count: 8)
        let afterGroup: [UInt8] = [1, 0, 0, 0, 0, 0, 0, 0]
        func isFile(_ node: String) -> Bool { !(node.hasPrefix("<") && node.hasSuffix(">")) }
        var input: [UInt8] = []
        for argument in command.arguments { input += Array(argument.utf8) + afterElement }
        input += afterGroup
        for (key, value) in command.environment {
            input += Array(key.utf8) + afterElement + Array(value.utf8) + afterElement
        }
        input += afterGroup
        input += Array(command.workingDirectory.utf8) + afterGroup
        for path in command.inputs where isFile(path) { input += Array(path.utf8) + afterElement }
        input += afterGroup
        for path in command.outputs where isFile(path) { input += Array(path.utf8) + afterElement }
        return String(decoding: md5Hex(input), as: UTF8.self)
    }
}
