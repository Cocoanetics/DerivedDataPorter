// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DerivedDataPorter",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DerivedDataPorter", targets: ["DerivedDataPorter"]),
        .executable(name: "ddporter", targets: ["ddporter"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0")
    ],
    targets: [
        // Everything a relocation does. No dependencies beyond the system's.
        .target(name: "DerivedDataPorter"),
        .executableTarget(
            name: "ddporter",
            dependencies: [
                "DerivedDataPorter",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "DerivedDataPorterTests",
            // The tool is run by the tests, so it is built for them.
            dependencies: ["DerivedDataPorter", "ddporter"],
            // What llbuild and the compilers compute themselves; Scripts/test-fixtures.py writes them.
            resources: [.copy("Fixtures")]
        ),
    ]
)
