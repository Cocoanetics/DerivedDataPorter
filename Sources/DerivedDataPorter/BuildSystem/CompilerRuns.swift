import Foundation

/// The compiler runs of the module step.
extension ModuleRelocator {
    /// The job in the driver's listing that does nothing but emit the module.
    static func moduleJob(in listing: String) -> (arguments: [String], environment: [String: String])? {
        for line in listing.split(separator: "\n") {
            let (words, comment) = shellWords(line)
            // The mode comes first. Further back, `-emit-module` is also what a precompiled module's
            // job passes on to Clang.
            guard words.count > 2, words[1] == "-frontend", words[2] == "-emit-module" else { continue }
            // After the arguments the driver lists what the job needs in its environment.
            var environment: [String: String] = [:]
            for assignment in comment {
                guard let equals = assignment.firstIndex(of: "=") else { continue }
                environment[String(assignment[..<equals])] = String(assignment[assignment.index(after: equals)...])
            }
            return (words, environment)
        }
        return nil
    }

    /// Runs a compiler and returns its exit status, or nil if it could not be started or had to be stopped.
    static func run(
        _ executable: String, _ arguments: [String], environment: [String: String], directory: String,
        output: String, errors: String
    ) -> Int32? {
        let files = FileManager.default
        guard files.createFile(atPath: output, contents: nil), files.createFile(atPath: errors, contents: nil),
            let outputHandle = FileHandle(forWritingAtPath: output),
            let errorHandle = FileHandle(forWritingAtPath: errors)
        else { return nil }
        defer {
            try? outputHandle.close()
            try? errorHandle.close()
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputHandle
        process.standardError = errorHandle
        guard ChildProcesses.shared.start(process) else { return nil }
        // A compiler that hangs must not hang the relocation.
        let identifier = process.processIdentifier
        let watchdog = DispatchWorkItem { kill(identifier, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + compilerTimeout, execute: watchdog)
        ChildProcesses.shared.wait(for: process)
        watchdog.cancel()
        return process.terminationReason == .exit ? process.terminationStatus : nil
    }

    static let compilerTimeout: TimeInterval = 600

    /// The variables through which Clang takes header search paths from the environment.
    static let searchPathVariables = [
        "CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "OBJCPLUS_INCLUDE_PATH",
    ]

    /// What those variables hold in a `swift build` that is started from the environment of this
    /// process.
    ///
    /// A build scans dependencies inside its build service, so the scan sees the environment of
    /// the service and not the recorded one that the compilers get. Xcode's service has no search
    /// paths in it. `swift build` is its own service, and `/usr/bin/swift` starts it through
    /// `xcrun`, which adds `CPATH=/usr/local/include` unless `SDKROOT` is set. The scan keeps its
    /// modules in a folder of `ModuleCache.noindex` that is named after a hash of all search
    /// paths: a driver that scans without that one fills a folder no build reads, and would miss
    /// a header the build finds there.
    static func launchedSearchPaths(scratch: String) -> [String: String] {
        var values = searchPathVariables.map { ProcessInfo.processInfo.environment[$0] ?? "" }
        let listing = scratch + "/search-paths"
        let script = searchPathVariables.map { "printf '%s\\n' \"$\($0)\"" }.joined(separator: "; ")
        if (try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)) != nil,
            run(
                "/usr/bin/xcrun", ["/bin/sh", "-c", script], environment: ProcessInfo.processInfo.environment,
                directory: "/", output: listing, errors: scratch + "/search-path-errors") == 0,
            let lines = try? String(contentsOfFile: listing, encoding: .utf8)
        {
            let launched = lines.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if launched.count >= values.count { values = Array(launched.prefix(values.count)) }
        }
        return Dictionary(uniqueKeysWithValues: zip(searchPathVariables, values).filter { !$0.1.isEmpty })
    }
}
