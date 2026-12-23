// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TurnBackTime",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TurnBackTimeCore", targets: ["TurnBackTimeCore"]),
        .executable(name: "turnback", targets: ["turnback"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        .package(url: "https://github.com/facebook/zstd", from: "1.5.6"),
        // Updates of the app. scripts/build-app.sh puts its framework in Contents/Frameworks.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: [
        .target(
            name: "TurnBackTimeCore",
            dependencies: [.product(name: "libzstd", package: "zstd")]
        ),
        .executableTarget(
            name: "turnback",
            dependencies: [
                "TurnBackTimeCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "TurnBackTimeApp",
            dependencies: ["TurnBackTimeCore", .product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "TurnBackTimeCoreTests", dependencies: ["TurnBackTimeCore"]),
        .testTarget(name: "TurnBackTimeAppTests", dependencies: ["TurnBackTimeApp"]),
    ],
    swiftLanguageModes: [.v5]
)
