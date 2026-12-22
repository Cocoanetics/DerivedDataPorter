import ArgumentParser

@main
struct DDPorter: ParsableCommand {
    /// The release this tool is built from; `relocate --json` reports it.
    static let version = "0.2.0"

    static let configuration = CommandConfiguration(
        commandName: "ddporter",
        abstract: "Reuse Xcode DerivedData and index data in another worktree.",
        discussion: """
            A build folder is full of absolute paths. ddporter clones one copy-on-write and rewrites \
            every path, signature and hash that depends on them, so that the build system accepts the \
            clone as its own in a second checkout.

            The folder can be an Xcode DerivedData folder or a SwiftPM scratch folder such as the \
            one sourcekit-lsp keeps. Each old path must be exactly as long as its replacement, \
            because paths are replaced inside binary files.
            """,
        version: version,
        subcommands: [Relocate.self, Check.self, UnitName.self, XcodeSuffix.self]
    )
}
