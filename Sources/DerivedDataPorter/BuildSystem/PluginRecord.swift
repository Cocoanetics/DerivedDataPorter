import CryptoKit
import Foundation

/// SwiftPM compiles the plugins of a package into `<scratch>/plugins/cache`, Xcode into
/// `<DerivedData>/Build/Products/PluginExecutables`. Both keep a record next to each plugin: the
/// compiler's command line, the environment it ran in, and a hash of both together with the
/// plugin's sources. A plugin is compiled again when that hash differs. The command line holds
/// paths of the build folder, so in a moved folder it always does.
///
/// The hash is the SHA-256 of the command line as Swift prints an array of strings, then
/// `key=value` and a newline for every environment variable of the build in the order of the
/// keys, then the contents of the source files. The record stores most of that environment,
/// but not all of it: a few variables, `TERM` and `SSH_AUTH_SOCK` among them, are in the hash
/// only. Their values are taken from this process. When the build ran with other values, the
/// old hash does not come out, the record stays as it is, and SwiftPM compiles the plugin.
enum PluginRecord {
    struct Outcome {
        var rewritten = 0
        /// Records whose hash the formula does not reproduce; SwiftPM compiles those plugins again.
        var unexplained = 0
    }

    /// `root` is the already patched build folder.
    static func relocate(root: String, mapping: PathMapping) -> Outcome {
        var outcome = Outcome()
        for directory in directories(in: root) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            for name in names.sorted() where name.hasSuffix("-state.json") {
                if relocate(recordAt: directory + "/" + name, mapping: mapping) {
                    outcome.rewritten += 1
                } else {
                    outcome.unexplained += 1
                }
            }
        }
        return outcome
    }

    /// Where records can be: in a scratch folder, in a DerivedData folder, and in a DerivedData
    /// folder that lies inside a scratch folder.
    private static func directories(in root: String) -> [String] {
        let products = "/Build/Products/PluginExecutables"
        let nested = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted()
        return [root + "/plugins/cache", root + products] + nested.map { root + "/" + $0 + products }
    }

    /// Variables SwiftPM hashes but leaves out of the record it stores.
    private static let unstored = [
        "TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID", "ITERM_PROFILE", "ITERM_SESSION_ID",
        "SECURITYSESSIONID", "LaunchInstanceID", "LC_TERMINAL", "LC_TERMINAL_VERSION", "CLICOLOR", "LS_COLORS",
        "VSCODE_IPC_HOOK_CLI", "HYPERFINE_RANDOMIZED_ENVIRONMENT_OFFSET", "SSH_AUTH_SOCK",
        "SWIFTPM_BUILD_SBOM_SPEC", "SWIFTPM_BUILD_SBOM_OUTPUT_DIR", "SWIFTPM_BUILD_SBOM_FILTER",
        "SWIFTPM_BUILD_SBOM_WARNING_ONLY", "SWIFTPM_REGISTRY_TOKEN", "SWIFTPM_REGISTRY_LOGIN",
        "SWIFTPM_REGISTRY_PASSWORD", "SWIFTPM_SOURCE_CONTROL_TOKEN", "SWIFTPM_NETRC_DATA",
    ]

    private struct Record: Decodable {
        let commandLine: [String]
        let environment: [String: String]
        let inputHash: String
    }

    private static func relocate(recordAt path: String, mapping: PathMapping) -> Bool {
        guard let data = FileManager.default.contents(atPath: path),
            let record = try? JSONDecoder().decode(Record.self, from: data)
        else { return false }
        // The sources stand between the path for diagnostics and the output.
        let arguments = record.commandLine
        guard let diagnostics = arguments.firstIndex(of: "-serialize-diagnostics-path"),
            let output = arguments.lastIndex(of: "-o"), diagnostics + 3 <= output
        else { return false }
        var sources: [[UInt8]] = []
        for source in arguments[(diagnostics + 3)..<output] {
            guard let contents = FileManager.default.contents(atPath: source) else { return false }
            sources.append([UInt8](contents))
        }

        func hash(reversed: Bool, unstored: [String: String]) -> String {
            func spell(_ text: String) -> String { reversed ? mapping.reversing(in: text) : text }
            var environment = record.environment.mapValues(spell)
            environment.merge(unstored) { stored, _ in stored }
            var input = Array(arguments.map(spell).description.utf8)
            for (key, value) in environment.sorted(by: { $0.key < $1.key }) {
                input += Array("\(key)=\(value)\n".utf8)
            }
            for source in sources { input += reversed ? mapping.reversing(source) : source }
            return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        }
        // The hash covers the whole environment of the build, the record only a part of it.
        // The rest is taken from this process, in every combination when there are few.
        let own = ProcessInfo.processInfo.environment
        let candidates = unstored.filter { own[$0] != nil && record.environment[$0] == nil }
        let all = (1 << candidates.count) - 1
        let masks = candidates.count <= 8 ? Array((0...all).reversed()) : [all, 0]
        var found: [String: String]?
        for mask in masks {
            var extra: [String: String] = [:]
            for (index, name) in candidates.enumerated() where mask & (1 << index) != 0 { extra[name] = own[name] }
            if hash(reversed: true, unstored: extra) == record.inputHash {
                found = extra
                break
            }
        }
        guard let found else { return false }
        let new = hash(reversed: false, unstored: found)
        guard new != record.inputHash else { return true }
        var bytes = [UInt8](data)
        let old = Array(record.inputHash.utf8)
        guard let range = bytes.firstRange(of: old), bytes[range.upperBound...].firstRange(of: old) == nil else {
            return false
        }
        bytes.replaceSubrange(range, with: Array(new.utf8))
        var info = stat()
        guard lstat(path, &info) == 0, (try? Data(bytes).write(to: URL(fileURLWithPath: path))) != nil else {
            return false
        }
        var times = [info.st_atimespec, info.st_mtimespec]
        utimensat(AT_FDCWD, path, &times, 0)
        return true
    }
}
