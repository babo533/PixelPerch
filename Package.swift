// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PixelPerch",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "perch", targets: ["Perch"]),
        .executable(name: "perch-discover", targets: ["PerchDiscover"]),
        .executable(name: "PixelPerchApp", targets: ["PixelPerchApp"]),
        .library(name: "SessionDiscovery", targets: ["SessionDiscovery"]),
        .library(name: "SessionCore", targets: ["SessionCore"]),
        .library(name: "AgentAdapters", targets: ["AgentAdapters"]),
        .library(name: "FocusAdapters", targets: ["FocusAdapters"]),
        .library(name: "ArtPacks", targets: ["ArtPacks"]),
        .library(name: "PerchCLI", targets: ["PerchCLI"])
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
        .target(
            name: "PerchCLI",
            dependencies: [
                "SessionDiscovery",
                "SessionCore",
                "AgentAdapters",
                "FocusAdapters",
                "ArtPacks"
            ]
        ),
        .executableTarget(
            name: "Perch",
            dependencies: ["PerchCLI"]
        ),
        .executableTarget(
            name: "PerchDiscover",
            dependencies: ["PerchCLI", "SessionDiscovery"]
        ),
        .executableTarget(
            name: "PixelPerchApp",
            dependencies: [
                "SessionDiscovery",
                "SessionCore",
                "AgentAdapters",
                "FocusAdapters",
                "ArtPacks"
            ]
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
        ),
        .testTarget(
            name: "PerchCLITests",
            dependencies: [
                "PerchCLI",
                "SessionDiscovery",
                "SessionCore",
                "AgentAdapters",
                "FocusAdapters",
                "ArtPacks"
            ]
        )
    ]
)
