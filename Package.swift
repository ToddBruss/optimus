// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Optimus",
    platforms: [.macOS("15.0")],
    targets: [
        .executableTarget(name: "Optimus", path: "Sources/Optimus"),
        .testTarget(name: "OptimusTests", dependencies: ["Optimus"], path: "Tests/OptimusTests"),
    ]
)
