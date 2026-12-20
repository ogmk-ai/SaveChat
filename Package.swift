// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SaveChat",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "SaveChat",
            path: "Sources/SaveChat",
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    ]
)
