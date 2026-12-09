import ArgumentParser
import DerivedDataPorter

struct UnitName: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unit-name",
        abstract: "Print the index-store unit file name for an output path (diagnostic)."
    )

    @Argument(help: "The output path as the compiler recorded it.")
    var outputPath: String

    func run() {
        print(BuildFolder.indexUnitName(forOutputPath: outputPath))
    }
}
