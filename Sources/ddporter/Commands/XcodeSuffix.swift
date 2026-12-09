import ArgumentParser
import DerivedDataPorter

struct XcodeSuffix: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcode-suffix",
        abstract: "Print the letters that end the name of Xcode's DerivedData folder for a project.",
        discussion: """
            Xcode keeps the build folder of a project in <name>-<letters> below its DerivedData \
            location. The letters stand for the path of what is opened, so the folder of another \
            checkout can be named before Xcode has opened it.
            """
    )

    @Argument(help: "The project, the workspace or the folder of a package, as it is opened in Xcode.")
    var path: String

    func run() {
        print(BuildFolder.xcodeFolderSuffix(forPath: path))
    }
}
