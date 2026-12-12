// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "StudioRec",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "StudioRec",
            path: "Sources/StudioRec"
        )
    ]
)
