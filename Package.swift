// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacXplorer",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "MacXplorer",
            path: "Sources/MacXplorer",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "MacXplorerTests",
            dependencies: ["MacXplorer"],
            path: "Tests/MacXplorerTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
