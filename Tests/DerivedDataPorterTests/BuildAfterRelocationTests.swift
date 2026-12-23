import Foundation
import Testing

@testable import DerivedDataPorter

/// A package of several targets that `swift build` builds, that is relocated, and that is built
/// again in the new checkout: what that build compiles.
@Suite("What the build after a relocation compiles", .enabled(if: Toolchain.isAvailable))
struct BuildAfterRelocationTests {
    /// Two libraries that are compiled with a folder of headers from the environment, as
    /// pkg-config gives it to `swift build`, and a third one that imports both.
    private static let manifest = """
        // swift-tools-version: 6.0
        import Foundation
        import PackageDescription

        func include(_ variable: String) -> [SwiftSetting] {
            [.unsafeFlags(["-Xcc", "-I" + (ProcessInfo.processInfo.environment[variable] ?? "/usr/include")])]
        }

        let package = Package(
            name: "Multi",
            targets: [
                .target(name: "Alpha", swiftSettings: include("ALPHA_INCLUDE")),
                .target(name: "Beta", swiftSettings: include("BETA_INCLUDE")),
                .target(name: "Gamma", dependencies: ["Alpha", "Beta"]),
            ]
        )

        """

    private func makePackage(at checkout: String) throws {
        try write(bytes(Self.manifest), to: checkout + "/Package.swift")
        for target in ["Alpha", "Beta"] {
            for number in 1...3 {
                let name = target.lowercased() + "\(number)"
                try write(
                    bytes("public func \(name)() -> Int { \(number) }\n"),
                    to: checkout + "/Sources/\(target)/\(target)\(number).swift")
            }
        }
        try write(
            bytes("import Alpha\nimport Beta\n\npublic func gamma() -> Int { alpha1() + beta1() }\n"),
            to: checkout + "/Sources/Gamma/Gamma.swift")
    }

    private func build(_ checkout: String, into scratch: String, alpha: String, beta: String) throws {
        try run(
            "/usr/bin/xcrun", ["swift", "build", "--scratch-path", scratch, "--build-system", "swiftbuild"],
            in: checkout, environment: ["ALPHA_INCLUDE": alpha, "BETA_INCLUDE": beta])
    }

    /// The plans of the build folder, one for each kind of build that ran in it.
    private func plans(in scratch: String) throws -> Set<String> {
        let buildData = scratch + "/out/Intermediates.noindex/XCBuildData"
        return Set(
            try FileManager.default.contentsOfDirectory(atPath: buildData)
                .filter { $0.hasSuffix(".xcbuilddata") }
                .map { buildData + "/" + $0 })
    }

    /// The sources compiled since a moment. The compiler writes the diagnostics of a source every
    /// time; an object file that comes out as it was it leaves alone.
    private func compiled(in scratch: String, since moment: Date) -> [String] {
        let listing = TreeListing(root: scratch)
        return listing.files.compactMap { file -> String? in
            guard file.contains("/Objects-normal/"), file.hasSuffix(".dia"),
                let modified = try? FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date,
                modified > moment
            else { return nil }
            // The diagnostics of the module and of its dependency scan stand beside no object file.
            let object = String(file.dropLast(".dia".count)) + ".o"
            guard FileManager.default.fileExists(atPath: object) else { return nil }
            return ((file as NSString).lastPathComponent as NSString).deletingPathExtension
        }
        .sorted()
    }

    @Test("Without an edit nothing is compiled, and after one only what was edited")
    func compilesWhatChanged() throws {
        try withScratchFolder { root in
            let old = root + "/work/Multi-agent-01"
            let new = root + "/work/Multi-agent-02"
            let oldScratch = root + "/scratch/Multi-agent-01"
            let newScratch = root + "/scratch/Multi-agent-02"
            let first = root + "/include/first"
            let second = root + "/include/second"
            try makeFolder(first)
            try makeFolder(second)
            try makePackage(at: old)

            // Builds in two environments leave a plan each, with other options for Alpha and Beta.
            try build(old, into: oldScratch, alpha: first, beta: first)
            try build(old, into: oldScratch, alpha: second, beta: second)
            // The last build compiles Alpha as the first plan and Beta as the second. Swift Build
            // keeps a limited number of plans, and the one of that build is gone.
            let kept = try plans(in: oldScratch)
            try build(old, into: oldScratch, alpha: first, beta: second)
            for plan in try plans(in: oldScratch).subtracting(kept) { try FileManager.default.removeItem(atPath: plan) }
            try #require(try plans(in: oldScratch).count == 2)

            try FileManager.default.copyItem(atPath: old, toPath: new)
            let report = try Relocation(
                oldWorktree: old, newWorktree: new, oldBuildFolder: oldScratch, newBuildFolder: newScratch
            ).run()
            // Alpha, Beta and Gamma, each with the plan that compiled it.
            #expect(report.buildRecords.rewritten == 3)
            #expect(report.buildRecords.unexplained == 0)

            var moment = Date()
            try build(new, into: newScratch, alpha: first, beta: second)
            #expect(compiled(in: newScratch, since: moment) == [])

            // One edited file of a target recompiles that file, not the target.
            for source in ["Alpha/Alpha1.swift", "Beta/Beta1.swift"] {
                let path = new + "/Sources/" + source
                try write(try contents(of: path) + bytes("// edited\n"), to: path)
            }
            moment = Date()
            try build(new, into: newScratch, alpha: first, beta: second)
            #expect(compiled(in: newScratch, since: moment) == ["Alpha1", "Beta1"])
        }
    }
}
