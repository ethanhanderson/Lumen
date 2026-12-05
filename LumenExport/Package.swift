// swift-tools-version: 6.4
import PackageDescription

// Verifier: compiler warnings fail the build.
let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
    name: "LumenExport",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "LumenExport", targets: ["LumenExport"]),
        .executable(name: "lumenexport", targets: ["LumenExportCLI"]),
    ],
    dependencies: [
        .package(path: "../LumenEngine"),
    ],
    targets: [
        .target(
            name: "LumenExport",
            dependencies: [.product(name: "LumenEngine", package: "LumenEngine")],
            swiftSettings: strict
        ),
        .executableTarget(
            name: "LumenExportCLI",
            dependencies: ["LumenExport", .product(name: "LumenEngine", package: "LumenEngine")],
            swiftSettings: strict
        ),
        .testTarget(
            name: "LumenExportTests",
            dependencies: ["LumenExport"]
        ),
    ]
)
