// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Macmap",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Macmap",
            path: "Sources/Macmap",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
