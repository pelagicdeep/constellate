// swift-tools-version:6.0
// Dev harness: builds the app as a plain executable with `swift build` for
// machines without Xcode (used by the headless --verify pipeline). The
// shippable build is Constellate.xcodeproj, which compiles the same sources
// into a sandboxed .app bundle.
import PackageDescription

let package = Package(
    name: "ConstellateDev",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "ConstellateKit")
    ],
    targets: [
        .executableTarget(
            name: "Constellate",
            dependencies: [
                .product(name: "ConstellateCore", package: "ConstellateKit")
            ],
            path: "Constellate",
            exclude: ["Info.plist", "Constellate.entitlements", "Assets.xcassets"],
            resources: [.copy("GraphShaders.metal")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
