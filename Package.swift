// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Clickless",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "Clickless",
            path: "Sources/Clickless",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
    ]
)
