import ArgumentParser
import DerivedDataPorter
import Foundation

struct Relocate: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Clone a build folder for another worktree and rewrite its paths.",
        discussion: """
            Clones the build folder of worktree A (copy-on-write), replaces every absolute path of A \
            and of the folder itself, recomputes the signatures and hashes derived from those paths, \
            gives files in worktree B that are identical to A the modification time they have in A, \
            and has the Swift compiler emit every module again whose recorded module names the new \
            paths change.
            """
    )

    @Option(name: .customLong("from-worktree"), help: "The worktree the build folder was built from.")
    var oldWorktree: String

    @Option(name: .customLong("to-worktree"), help: "The worktree that will use the clone.")
    var newWorktree: String

    @Option(
        name: [.customLong("from-derived-data"), .customLong("from-scratch-path")],
        help: "The build folder to clone: Xcode's DerivedData folder or the scratch folder of swift build.")
    var oldDerivedData: String

    @Option(
        name: [.customLong("to-derived-data"), .customLong("to-scratch-path")], help: "Where to create the clone.")
    var newDerivedData: String

    @Option(
        name: .customLong("from-other"),
        help: """
            Another folder the build folder names that has a different path for the new worktree, \
            such as the second folder Xcode keeps for a package. Its path is replaced, the folder \
            is not touched. Repeatable, with a --to-other each.
            """)
    var oldOthers: [String] = []

    @Option(name: .customLong("to-other"), help: "The path that replaces the --from-other at the same position.")
    var newOthers: [String] = []

    @Flag(help: "The destination already exists as a copy of the source; only patch it.")
    var inPlace = false

    @Flag(help: "Leave modification times in the new worktree alone.")
    var noSourceTimes = false

    @Flag(help: "Keep the build logs, which cannot be patched.")
    var keepLogs = false

    @Flag(
        help: """
            Leave Swift modules as they are. No compiler runs then, but the first edit of a target \
            recompiles every target that imports it.
            """)
    var skipModules = false

    @Flag(
        help: """
            Read every patched or changed file in the final check for old paths, not only around \
            the places where the scan or --scan-index found a path may begin.
            """)
    var verifyAll = false

    @Option(help: "Read a seed scan index, or write it with --prepare-index-only.")
    var scanIndex: String?

    @Flag(help: "Write --scan-index for the source seed without cloning or relocating it.")
    var prepareIndexOnly = false

    @Flag(
        help: """
            Print the report as one JSON object on standard output instead of the table. Exits with \
            2 if a file still mentions an old path, 143 after SIGTERM, 64 after a usage error, 1 \
            after any other error.
            """)
    var json = false

    @Flag(help: "Print each step's progress on standard error, one JSON object a line.")
    var progressJson = false

    @Option(help: "Use at most this many scan workers, the calling thread included.")
    var maxWorkers: Int?

    @Flag(
        help: """
            Read changes to the running relocation from standard input, one a line: `max-workers <n>` \
            sets the worker cap, `raise user-initiated` (or another QoS class) raises the QoS.
            """)
    var controlStdin = false

    func validate() throws {
        if prepareIndexOnly && scanIndex == nil {
            throw ValidationError("--prepare-index-only requires --scan-index.")
        }
        guard oldOthers.count == newOthers.count else {
            throw ValidationError("Every --from-other needs a --to-other.")
        }
    }

    func run() throws {
        let termination = Termination()
        let relocation = try Relocation(
            oldWorktree: oldWorktree,
            newWorktree: newWorktree,
            oldBuildFolder: oldDerivedData,
            newBuildFolder: newDerivedData,
            otherFolders: zip(oldOthers, newOthers).map { (old: $0, new: $1) },
            clones: !inPlace,
            alignsSourceTimes: !noSourceTimes,
            keepsLogs: keepLogs,
            refreshesModules: !skipModules,
            verifiesAll: verifyAll
        )
        let indexURL = scanIndex.map { URL(fileURLWithPath: $0) }
        if prepareIndexOnly, let indexURL {
            let start = Date()
            try relocation.prepareIndex(at: indexURL)
            termination.finish()
            if json { try printJSON(ReportJSON(preparedIndexIn: Date().timeIntervalSince(start))) }
            return
        }
        let progress = ProgressLines(isEnabled: progressJson)
        let priority = RelocationPriority(maximumWorkers: maxWorkers)
        if controlStdin { PriorityControl.listen(changing: priority) }
        let report: Relocation.Report
        do {
            report = try termination.cancellable {
                try relocation.run(
                    indexAt: indexURL, priority: priority, isCancelled: { termination.isRequested },
                    progress: progress.write)
            }
        } catch is CancellationError {
            throw ExitCode(Termination.exitCode)
        }
        if json {
            try printJSON(ReportJSON(report))
        } else {
            print(report.summary)
            print(
                "scan: \(report.scannedBytes) bytes, \(report.indexedFiles) indexed files skipped, "
                    + "\(report.recordedFiles) patched at recorded offsets, \(report.patchedFiles) patched files"
            )
        }
        if !report.isComplete { throw ExitCode(2) }
    }

    private func printJSON(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
