// swift-tools-version: 6.4
import PackageDescription

// `scenelib`: the Swift tool that writes and checks the generated parts of the scene libraries
// (Lumen `REPO_MAP.md`, invariant I-APP-SCN-5). It replaces the Python scripts that were in this folder.
// The library JSON files are the source of truth. Only the scenes that one table builds whole
// (the Examples library and the lower thirds) and the engine test fixtures are generated here.
let package = Package(
    name: "SceneLibrary",
    platforms: [
        .macOS(.v27)
    ],
    products: [
        .executable(name: "scenelib", targets: ["scenelib"])
    ],
    dependencies: [
        .package(path: "../../../LumenEngine"),
        .package(path: "../../../LumenExport")
    ],
    targets: [
        .target(
            name: "SceneLibraryKit",
            dependencies: [
                .product(name: "LumenEngine", package: "LumenEngine"),
                .product(name: "LumenExport", package: "LumenExport")
            ]
        ),
        .executableTarget(
            name: "scenelib",
            dependencies: ["SceneLibraryKit"]
        ),
        .testTarget(
            name: "SceneLibraryKitTests",
            dependencies: ["SceneLibraryKit"]
        )
    ]
)
