// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MusicGenerateEditor",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "MusicGenerateEditor", targets: ["MusicGenerateEditor"])
    ],
    targets: [
        .target(name: "MusicGenerateCore", path: "Sources/MusicGenerateCore"),
        .executableTarget(
            name: "MusicGenerateEditor",
            dependencies: ["MusicGenerateCore"],
            path: "Sources/MusicGenerateEditor"
        ),
        .executableTarget(
            name: "MusicGenerateCLI",
            dependencies: ["MusicGenerateCore"],
            path: "Sources/MusicGenerateCLI"
        ),
        .testTarget(
            name: "MusicGenerateCoreTests",
            dependencies: ["MusicGenerateCore"],
            path: "Tests/MusicGenerateCoreTests"
        ),
    ]
)
