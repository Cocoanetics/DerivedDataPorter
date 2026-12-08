// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Greeter",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "Greeter", targets: ["Greeter"])],
    targets: [.target(name: "Greeter")]
)
