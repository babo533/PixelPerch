// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PixelPerch",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "perch-discover", targets: ["PerchDiscover"])
    ],
    targets: [
        .target(name: "SessionDiscovery"),
        .executableTarget(name: "PerchDiscover", dependencies: ["SessionDiscovery"]),
        .testTarget(name: "SessionDiscoveryTests", dependencies: ["SessionDiscovery"])
    ]
)
