// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MouseVision",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "GazeCore", swiftSettings: [.unsafeFlags(["-Xcc", "-DACCELERATE_NEW_LAPACK"])]),
        .executableTarget(name: "MouseVision", dependencies: ["GazeCore"]),
        .executableTarget(name: "GazeCoreTests", dependencies: ["GazeCore"], path: "Tests/GazeCoreTests")
    ]
)
