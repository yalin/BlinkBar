// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BlinkBar",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "BlinkBarCore"),
        .executableTarget(name: "BlinkBar", dependencies: ["BlinkBarCore"]),
        .testTarget(name: "BlinkBarCoreTests", dependencies: ["BlinkBarCore"]),
    ]
)
