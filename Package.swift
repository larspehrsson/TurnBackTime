// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "UltraBackup",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "UltraBackupCore", targets: ["UltraBackupCore"]),
        .executable(name: "ultrabackup", targets: ["ultrabackup"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        .package(url: "https://github.com/facebook/zstd", from: "1.5.6"),
        // Updates of the app. scripts/build-app.sh puts its framework in Contents/Frameworks.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: [
        .target(
            name: "UltraBackupCore",
            dependencies: [.product(name: "libzstd", package: "zstd")]
        ),
        .executableTarget(
            name: "ultrabackup",
            dependencies: [
                "UltraBackupCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        // Not called "UltraBackup": on a Mac disk that is the same name as the tool above.
        .executableTarget(
            name: "UltraBackupApp",
            dependencies: ["UltraBackupCore", .product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "UltraBackupCoreTests", dependencies: ["UltraBackupCore"]),
        .testTarget(name: "UltraBackupAppTests", dependencies: ["UltraBackupApp"]),
    ],
    swiftLanguageModes: [.v5]
)
