import Foundation

/// Swift Build's signature of a task, as it hands it to llbuild.
enum TaskSignature {
    private static let separator = [UInt8](repeating: 0, count: 8)

    /// Arguments the Swift compiler spec declares as not affecting outputs.
    static func withoutOutputAgnosticArguments(_ arguments: [[UInt8]]) -> [[UInt8]] {
        let withValue: Set<[UInt8]> = [Array("-index-store-path".utf8), Array("-index-unit-output-path".utf8)]
        var result: [[UInt8]] = []
        var previous: [UInt8]?
        for argument in arguments {
            let prefix = Array(argument.prefix { $0 != UInt8(ascii: "=") })
            let skip =
                argument == Array("-v".utf8) || withValue.contains(argument)
                || previous.map(withValue.contains) == true || prefix == Array("-diagnostic-style".utf8)
            if !skip { result.append(argument) }
            previous = argument
        }
        return result
    }

    /// Arguments the clang compiler spec declares as not affecting outputs.
    static func withoutClangOutputAgnosticArguments(_ arguments: [[UInt8]]) -> [[UInt8]] {
        let flags = Set(
            """
            -fshow-column -fno-show-column -fshow-source-location -fno-show-source-location -fcaret-diagnostics \
            -fno-caret-diagnostics -fcolor-diagnostics -fno-color-diagnostics -fansi-escape-codes \
            -fdiagnostics-show-option -fno-diagnostics-show-option -fdiagnostics-show-hotness \
            -fno-diagnostics-show-hotness -fdiagnostics-fixit-info -fno-diagnostics-fixit-info \
            -fdiagnostics-print-source-range-info -fdiagnostics-parseable-fixits -fno-elide-type \
            -fdiagnostics-show-template-tree -fdiagnostics-show-note-include-stack \
            -fno-diagnostics-show-note-include-stack -fmodules-validate-once-per-build-session
            """.split(separator: " ").map { Array($0.utf8) })
        let prefixes = [
            "-fdiagnostics-format=", "-fdiagnostics-show-category=", "-fdiagnostics-hotness-threshold=",
            "-fmessage-length=", "-fmacro-backtrace-limit=", "-fbuild-session-timestamp=",
            "-fdiagnostics-add-output=",
        ].map { Array($0.utf8) }
        let withValue: Set<[UInt8]> = [Array("-index-store-path".utf8), Array("-index-unit-output-path".utf8)]
        var result: [[UInt8]] = []
        var previous: [UInt8]?
        for argument in arguments {
            let skip =
                flags.contains(argument) || withValue.contains(argument)
                || prefixes.contains { argument.starts(with: $0) } || previous.map(withValue.contains) == true
            if !skip { result.append(argument) }
            previous = argument
        }
        return result
    }

    /// In-process task: action hash, each argument, environment, additional data.
    static func inProcess(
        actionHash: [UInt8], arguments: [[UInt8]], environment: [(key: [UInt8], value: [UInt8])], additional: [UInt8]
    ) -> [UInt8] {
        var input = actionHash
        for argument in arguments { input += argument + separator }
        for (key, value) in environment { input += key + separator + value + separator }
        input += additional
        return md5Hex(input)
    }

    /// Spawned process (`shell` tool), computed from the manifest entry.
    static func shell(
        arguments: [String], environment: [(String, String)], dependencyPaths: [String], dependencyStyle: String?,
        canSafelyInterrupt: Bool, additional: [UInt8]
    ) -> [UInt8] {
        var input: [UInt8] = []
        for argument in arguments { input += Array(argument.utf8) }
        for (key, value) in environment { input += Array(key.utf8) + separator + Array(value.utf8) + separator }
        if let dependencyStyle {
            for path in dependencyPaths { input += Array(path.utf8) }
            input += Array(dependencyStyle.utf8)
        }
        input += Array((canSafelyInterrupt ? "false" : "true").utf8)
        input += additional
        return md5Hex(input)
    }
}
