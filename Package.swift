// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "StudioRec",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "StudioRec",
            path: "Sources/StudioRec",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
