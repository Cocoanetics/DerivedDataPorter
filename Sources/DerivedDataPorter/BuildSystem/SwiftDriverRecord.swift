import CryptoKit
import Foundation

/// The Swift driver refuses its incremental state when the hash of its arguments differs
/// from the one in the build record, and then recompiles the whole module. The record sits
/// in `<module>-primary.priors`; the hash is the SHA-256 of the parsed options that affect
/// incremental builds, each rendered as the driver prints it and joined without separator.
enum SwiftDriverRecord {
    struct Outcome {
        var rewritten = 0
        var unexplained = 0
        mutating func add(_ other: Outcome) {
            rewritten += other.rewritten
            unexplained += other.unexplained
        }
    }

    private struct Option {
        let kind: Character
        let affectsIncrementalBuild: Bool
    }

    private static let options: [String: Option] = {
        var table: [String: Option] = [:]
        // Options of Xcode's driver that the open-source table does not list.
        let additions: [Substring] = ["f -emit-localized-strings", "s -emit-localized-strings-path"]
        for line in swiftDriverOptionTable.split(separator: "\n") + additions {
            guard let space = line.firstIndex(of: " "), let kind = line.first else { continue }
            let spelling = String(line[line.index(after: space)...])
            table[spelling] = Option(kind: kind, affectsIncrementalBuild: !line[..<space].contains("!"))
        }
        return table
    }()

    private static let joinedSpellings: [String] =
        options
        .filter { "jJc".contains($0.value.kind) }
        .map(\.key)
        .sorted { $0.utf8.count > $1.utf8.count }

    /// A value as the driver writes it: in quotes once a character could mean something to a
    /// shell. An empty value has no such character and stays empty, as the driver leaves it.
    private static func shellEscaped(_ string: String) -> String {
        let safe = string.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
                || "_@%+=:,./-".utf8.contains(byte)
        }
        if safe { return string }
        return "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The hash for driver arguments (without the compiler path), or nil if an option is unknown.
    static func argumentsHash(_ arguments: [String]) -> String? {
        var input = ""
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            guard argument.hasPrefix("-"), argument != "-" else { continue }  // inputs and @files
            let rendered: String
            let option: Option
            if let exact = options[argument] {
                option = exact
                switch exact.kind {
                case "f": rendered = argument
                case "s", "J":
                    guard index < arguments.count else { return nil }
                    rendered = argument + " " + shellEscaped(arguments[index])
                    index += 1
                case "r":
                    rendered = ([argument] + arguments[index...].map(shellEscaped)).joined(separator: " ")
                    index = arguments.count
                default: rendered = shellEscaped(argument)
                }
            } else if let spelling = joinedSpellings.first(where: { argument.hasPrefix($0) }),
                let joined = options[spelling]
            {
                option = joined
                rendered =
                    joined.kind == "J"
                    ? spelling + " " + shellEscaped(String(argument.dropFirst(spelling.count)))
                    : shellEscaped(argument)
            } else {
                return nil
            }
            if option.affectsIncrementalBuild { input += rendered }
        }
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Replaces the arguments hash in every build record whose stored hash the old paths reproduce.
    ///
    /// A build folder keeps a plan for every kind of build that ran in it, `swift build` and
    /// `swift build --build-tests` for one, and each plan names the same records with arguments
    /// of its own (`-enable-testing`). Only the plan of the build that wrote a record gives its
    /// hash, so a record is offered the hashes of every plan that names it.
    static func relocate(buildData: String, mapping: PathMapping) -> Outcome {
        var hashes: [String: [(old: String, new: String)]] = [:]
        var records: [String] = []
        var unhashed: Set<String> = []
        let entries = ((try? FileManager.default.contentsOfDirectory(atPath: buildData)) ?? []).sorted()
        for entry in entries where entry.hasSuffix(".xcbuilddata") {
            guard let store = try? TaskStore(contentsOf: buildData + "/" + entry + "/task-store.msgpack") else {
                continue
            }
            for task in store.tasks where task.description.hasPrefix("SwiftDriver Compilation ") {
                let all = task.arguments.map { String(decoding: $0, as: UTF8.self) }
                guard let separator = all.firstIndex(of: "--"), separator + 2 <= all.count,
                    let mapIndex = all.firstIndex(of: "-output-file-map"), mapIndex + 1 < all.count
                else { continue }
                let arguments = Array(all[(separator + 2)...])
                let directory = (all[mapIndex + 1] as NSString).deletingLastPathComponent
                let named = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
                    .filter { $0.hasSuffix(".priors") }
                    .map { directory + "/" + $0 }
                guard let new = argumentsHash(arguments),
                    let old = argumentsHash(arguments.map { mapping.reversing(in: $0) })
                else {
                    unhashed.formUnion(named)
                    continue
                }
                for record in named {
                    if hashes[record] == nil { records.append(record) }
                    if hashes[record, default: []].contains(where: { $0.old == old }) { continue }
                    hashes[record, default: []].append((old, new))
                }
            }
        }
        var outcome = Outcome()
        outcome.unexplained = unhashed.subtracting(records).count
        for record in records {
            let offered = hashes[record] ?? []
            let patterns = offered.filter { $0.old != $0.new }.map {
                BytePattern(old: Array($0.old.utf8), new: Array($0.new.utf8))
            }
            // A plan whose arguments name no moved path explains a record that keeps its hash.
            guard !patterns.isEmpty else { continue }
            let patched = (try? FilePatcher.patch(fileAt: record, patterns: patterns)) ?? 0
            if patched > 0 {
                outcome.rewritten += 1
            } else if patterns.count == offered.count {
                outcome.unexplained += 1
            }
        }
        return outcome
    }
}
