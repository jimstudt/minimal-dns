// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MinimalDNS",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "MinimalDNS", targets: ["MinimalDNS"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-system.git", from: "1.6.1"),
        .package(url: "https://github.com/apple/swift-async-algorithms.git", from: "1.0.0")
    ],
    targets: [
        .target(
            name: "MinimalDNS",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "AsyncAlgorithms", package: "swift-async-algorithms")
            ],
            plugins: [
                "IngestTable46"
            ]
        ),
        .executableTarget(
            name: "IngestTable46Tool"
        ),
        .plugin(
            name: "IngestTable46",
            capability: .buildTool(),
            dependencies: [
                "IngestTable46Tool"
            ]
        ),
        .testTarget(
            name: "MinimalDNSTests",
            dependencies: [
                "MinimalDNS",
                .product(name: "Logging", package: "swift-log")
            ]
        )
    ]
)
