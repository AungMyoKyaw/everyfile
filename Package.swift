// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EveryFile",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "EveryFileCore", targets: ["EveryFileCore"]),
        .executable(name: "ef", targets: ["EveryFileCLI"])
    ],
    targets: [
        .target(
            name: "EveryFileCore",
            path: "Sources/EveryFileCore",
            linkerSettings: [
                .linkedFramework("CoreServices"),
                .linkedFramework("Foundation"),
                .linkedFramework("ImageIO"),
                .linkedFramework("AVFoundation")
            ]
        ),
        .executableTarget(
            name: "EveryFileCLI",
            dependencies: ["EveryFileCore"],
            path: "Sources/EveryFileCLI"
        ),
        .testTarget(
            name: "EveryFileCoreTests",
            dependencies: ["EveryFileCore"],
            path: "Tests/EveryFileCoreTests"
        )
    ]
)
