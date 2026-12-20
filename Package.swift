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
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        // Share the C module with consumers that use SQLiteKit.
        .package(url: "https://github.com/stephencelis/CSQLite", exact: "3.50.4"),
    ],
    targets: [
        // Everything a relocation does.
        .target(
            name: "DerivedDataPorter",
            dependencies: [.product(name: "SQLiteSwiftCSQLite", package: "CSQLite")]
        ),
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
            dependencies: [
                "DerivedDataPorter", "ddporter",
                .product(name: "SQLiteSwiftCSQLite", package: "CSQLite"),
            ],
            // What llbuild and the compilers compute themselves; Scripts/test-fixtures.py writes them.
            resources: [.copy("Fixtures")]
        ),
    ]
)
