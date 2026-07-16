// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "ConstellateKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ConstellateCore", targets: ["ConstellateCore"])
    ],
    targets: [
        .target(
            name: "ConstellateCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "ConstellateCoreTests",
            dependencies: ["ConstellateCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
