// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "StudioRec",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "StudioRec",
            path: "Sources/StudioRec"
        )
    ]
)
