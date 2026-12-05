// swift-tools-version: 6.4
import PackageDescription

// LumenKit: the scene store and the agent control surface of the Lumen app (REPO_MAP.md).
// One target per capability. The target graph is the dependency rule: an undeclared import fails the build.
let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
    name: "LumenKit",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "LumenComponents", targets: ["LumenComponents"]),
        .library(name: "LumenEdit", targets: ["LumenEdit"]),
        .library(name: "LumenStore", targets: ["LumenStore"]),
        .library(name: "LumenControl", targets: ["LumenControl"]),
        .executable(name: "lumen", targets: ["lumen"])
    ],
    dependencies: [
        .package(path: "../../../LumenEngine"),
        .package(path: "../../../LumenExport"),
        // The official MCP SDK (stdio server). It implements spec 2025-11-25 (CAVEATS C33).
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1")
    ],
    targets: [
        // The scene model: document, timeline, manifests, component catalog, validation. Foundation only
        // (I-APP-STR-1). The app and the tools compile this one copy.
        .target(name: "LumenComponents", exclude: ["LumenComponents.docc"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Typed scene edits: operations, digest, outline. Pure functions on the model.
        .target(
            name: "LumenEdit",
            dependencies: ["LumenComponents"],
            // `components.v1.json`: the shipped component catalog. `lumen catalog export` writes it from the engine.
            resources: [.copy("Resources/components.v1.json")],
            swiftSettings: strict
        ),
        // The scene database. The only target that imports SwiftData (I-APP-DB-1).
        .target(name: "LumenStore", dependencies: ["LumenComponents", "LumenEdit"], swiftSettings: strict),
        // The control surface: one command table, the service protocol, the wire messages, the socket.
        .target(name: "LumenControl", dependencies: ["LumenComponents", "LumenEdit", "LumenStore"], swiftSettings: strict),
        // `lumen`: the CLI, and `lumen mcp`, the MCP server. Both run the command table.
        .executableTarget(
            name: "lumen",
            dependencies: [
                "LumenControl",
                .product(name: "LumenEngine", package: "LumenEngine"),
                .product(name: "LumenExport", package: "LumenExport"),
                .product(name: "MCP", package: "swift-sdk")
            ],
            swiftSettings: strict
        ),
        .testTarget(
            name: "LumenComponentsTests",
            dependencies: ["LumenComponents", .product(name: "LumenEngine", package: "LumenEngine")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "LumenEditTests", dependencies: ["LumenEdit"], swiftSettings: strict),
        .testTarget(name: "LumenStoreTests", dependencies: ["LumenStore"], swiftSettings: strict),
        .testTarget(name: "LumenControlTests", dependencies: ["LumenControl"], swiftSettings: strict)
    ]
)
