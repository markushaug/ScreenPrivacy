// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ScreenPrivacy",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(
            name: "ScreenPrivacy",
            path: "Sources/ScreenPrivacy"
        )
    ]
)
