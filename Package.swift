// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ContextSyncOSS",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "ContextSyncCore", targets: ["ContextSyncCore"]),
        .executable(name: "ContextSyncApp", targets: ["ContextSyncApp"])
    ],
    targets: [
        .target(
            name: "ContextSyncCore",
            path: "Sources/ContextSyncCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "ContextSyncApp",
            dependencies: ["ContextSyncCore"],
            path: "Sources/ContextSyncApp",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "ContextSyncCoreTests",
            dependencies: ["ContextSyncCore"],
            path: "Tests/ContextSyncCoreTests"
        )
    ]
)
