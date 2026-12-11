// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PixelPerch",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "perch-discover", targets: ["PerchDiscover"]),
        .library(name: "SessionDiscovery", targets: ["SessionDiscovery"]),
        .library(name: "SessionCore", targets: ["SessionCore"]),
        .library(name: "AgentAdapters", targets: ["AgentAdapters"]),
        .library(name: "FocusAdapters", targets: ["FocusAdapters"]),
        .library(name: "ArtPacks", targets: ["ArtPacks"])
    ],
    targets: [
        .target(
            name: "SessionDiscovery"
        ),
        .target(
            name: "SessionCore",
            dependencies: ["SessionDiscovery"]
        ),
        .target(
            name: "AgentAdapters",
            dependencies: ["SessionCore", "SessionDiscovery"]
        ),
        .target(
            name: "FocusAdapters",
            dependencies: ["SessionDiscovery"]
        ),
        .target(
            name: "ArtPacks",
            dependencies: ["SessionCore"]
        ),
        .executableTarget(
            name: "PerchDiscover",
            dependencies: ["SessionDiscovery"]
        ),
        .testTarget(
            name: "SessionDiscoveryTests",
            dependencies: ["SessionDiscovery"]
        ),
        .testTarget(
            name: "SessionCoreTests",
            dependencies: ["SessionCore", "SessionDiscovery"]
        ),
        .testTarget(
            name: "AgentAdaptersTests",
            dependencies: ["AgentAdapters", "SessionCore", "SessionDiscovery"]
        ),
        .testTarget(
            name: "FocusAdaptersTests",
            dependencies: ["FocusAdapters", "SessionDiscovery"]
        ),
        .testTarget(
            name: "ArtPacksTests",
            dependencies: ["ArtPacks", "SessionCore"]
        )
    ]
)
