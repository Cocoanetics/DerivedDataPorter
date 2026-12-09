import ArgumentParser
import DerivedDataPorter

struct Check: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List files in a build folder that still mention the given paths.",
        discussion: "Exits with status 2 if any file does."
    )

    @Option(name: .customLong("path"), help: "An absolute path that should no longer occur. Repeatable.")
    var paths: [String]

    @Argument(help: "The build folder to search.")
    var folder: String

    func run() throws {
        let leftovers = BuildFolder.files(in: folder, mentioning: paths)
        print("\(leftovers.count) files still mention an old path")
        for path in leftovers { print("  \(path)") }
        if !leftovers.isEmpty { throw ExitCode(2) }
    }
}
