// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "iMessageExporter",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "iMessageExporter",
            path: "Sources/iMessageExporter",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        )
    ]
)
