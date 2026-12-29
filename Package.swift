// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FMS",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "FMSCore"),
        .executableTarget(name: "FMS", dependencies: ["FMSCore"]),
        .testTarget(name: "FMSCoreTests", dependencies: ["FMSCore", "FMS"]),
    ]
)
