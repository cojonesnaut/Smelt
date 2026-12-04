// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Smelt",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Smelt",
            path: "Sources/Smelt",
            swiftSettings: [.unsafeFlags(["-Osize"])]
        )
    ]
)
