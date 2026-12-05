// swift-tools-version: 6.4
import PackageDescription

// macOS 27: the shaders compile as Metal 4.1 (the Metal language version follows the deployment target).
// Every target uses the Swift 6 language mode. Verifier: compiler warnings fail the build.
let strict: [SwiftSetting] = [.swiftLanguageMode(.v6), .treatAllWarnings(as: .error)]

let package = Package(
    name: "LumenEngine",
    platforms: [
        .macOS(.v27)
    ],
    products: [
        .library(name: "LumenEngine", targets: ["LumenEngine"]),
        .executable(name: "lumenctl", targets: ["lumenctl"])
    ],
    targets: [
        .target(
            name: "LumenEngine",
            path: "Sources/LumenEngine",
            resources: [
                .copy("Resources/FilmStockLuts.bin"),
                .copy("Resources/Fonts"),
                .copy("Resources/ShaderParameters.json")
            ],
            swiftSettings: strict
        ),
        .executableTarget(
            name: "lumenctl",
            dependencies: ["LumenEngine"],
            path: "Sources/lumenctl",
            swiftSettings: strict
        ),
        .testTarget(
            name: "LumenEngineTests",
            dependencies: ["LumenEngine"],
            path: "Tests/LumenEngineTests",
            resources: [
                .copy("Fixtures")
            ],
            swiftSettings: strict
        )
    ]
)
