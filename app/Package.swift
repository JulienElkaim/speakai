// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SpeakAI",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "SpeakAI",
            path: "Sources/SpeakAI"
        )
    ]
)
