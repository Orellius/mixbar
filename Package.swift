// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MixBar",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "MixerCore", targets: ["MixerCore"]),
        .library(name: "MixerAudio", targets: ["MixerAudio"]),
        .executable(name: "MixBar", targets: ["MixBar"])
    ],
    targets: [
        .target(
            name: "MixerCore",
            path: "Sources/MixerCore"
        ),
        .target(
            name: "MixerAudio",
            dependencies: ["MixerCore"],
            path: "Sources/MixerAudio"
        ),
        .executableTarget(
            name: "MixBar",
            dependencies: ["MixerCore", "MixerAudio"],
            path: "Sources/MixBar"
        ),
        .testTarget(
            name: "MixerCoreTests",
            dependencies: ["MixerCore"],
            path: "Tests/MixerCoreTests"
        )
    ]
)
