import Foundation
import Metal
import XCTest
@testable import LumenEngine

/// Scene files for the tests. The engine holds no scenes, so a test loads a scene file the way a host does.
///
/// - `Fixtures/` (test resources, made by `Tools/Fixtures/make_fixtures.py`): copies of a few NCBF scene files
///   and their asset folders, with small photos. Engine behavior tests use these.
/// - The app libraries (`../LumenApp/Libraries/<folder>/<library>`): content tests read every scene of folder `ncbf`.
///   They skip only when the Lumen repo is not next to the engine.
enum Fixtures {
    static var root: URL {
        guard let url = Bundle.module.url(forResource: "Fixtures", withExtension: nil) else {
            fatalError("the Fixtures resource folder is missing from the test bundle")
        }
        return url
    }

    static func sceneURL(_ id: String) -> URL {
        root.appendingPathComponent("scenes/\(id).lumen.json")
    }

    static func assets(_ id: String) -> URL {
        root.appendingPathComponent("assets/\(id)", isDirectory: true)
    }

    static func exampleURL(_ name: String) -> URL {
        root.appendingPathComponent("examples/\(name).lumen.json")
    }

    static func document(_ id: String) throws -> SceneDocument {
        try SceneDocument.decode(json: Data(contentsOf: sceneURL(id)))
    }

    /// A renderer with fixture scene `id` loaded from its file, with its asset folder.
    static func renderer(_ id: String, device: MTLDevice? = nil) throws -> ShaderRenderer {
        let renderer = try ShaderRenderer(device: device)
        try renderer.setScene(contentsOf: sceneURL(id), assetDirectory: assets(id))
        return renderer
    }

    // MARK: The app libraries
    //
    // Layout (Lumen repo): `Libraries/<folder>/folder.json`, then `Libraries/<folder>/<library id>/` with
    // `library.json`, `categories/<c>/category.json`, `categories/<c>/scenes/<id>.lumen.json` and the asset folder
    // that `library.json` names (`assets/<scene.assets.folder ?? scene id>/`).

    struct AppScene {
        var folder: String
        var library: String
        var category: String
        /// `image` (stills) or `video` (timed), from `category.json`.
        var media: String
        var id: String
        var file: URL
        var document: SceneDocument
        var assets: URL
    }

    /// `../LumenApp/Libraries`, found from this source file.
    static let appLibraries = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("LumenApp/Libraries", isDirectory: true)

    /// Skips the test only on a machine that has no `LumenApp` folder next to the engine.
    static func requireAppLibraries() throws {
        guard FileManager.default.fileExists(atPath: appLibraries.path) else {
            throw XCTSkip("the LumenApp folder is not at \(appLibraries.deletingLastPathComponent().path)")
        }
    }

    /// Every library directory `Libraries/<folder>/<library>` that has a `library.json`, sorted by path.
    /// Pass `folder` to list one folder (`ncbf`, `examples`). Fails the test when none is found.
    static func appLibraryDirectories(folder: String? = nil) throws -> [URL] {
        try requireAppLibraries()
        let fm = FileManager.default
        let folders = try fm.contentsOfDirectory(at: appLibraries, includingPropertiesForKeys: nil)
            .filter { folder == nil || $0.lastPathComponent == folder }
        let libraries = try folders.flatMap { try fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("library.json").path) }
            .sorted { $0.path < $1.path }
        XCTAssertFalse(libraries.isEmpty, "no library under \(appLibraries.path) (folder: \(folder ?? "any"))")
        return libraries
    }

    /// The scenes of the library directories, in manifest order (libraries by path, categories and scenes as the
    /// manifests list them). `category` keeps one category id.
    static func appScenes(folder: String? = nil, category: String? = nil) throws -> [AppScene] {
        struct LibraryManifest: Decodable { var assets: String?; var categories: [String] }
        struct CategoryManifest: Decodable { var id: String; var media: String?; var scenes: [String] }
        var result: [AppScene] = []
        for dir in try appLibraryDirectories(folder: folder) {
            let library = try JSONDecoder().decode(LibraryManifest.self, from: Data(contentsOf: dir.appendingPathComponent("library.json")))
            let assetRoot = dir.appendingPathComponent(library.assets ?? "assets", isDirectory: true)
            for categoryPath in library.categories {
                let categoryURL = dir.appendingPathComponent(categoryPath)
                let manifest = try JSONDecoder().decode(CategoryManifest.self, from: Data(contentsOf: categoryURL))
                if let category, manifest.id != category { continue }
                for path in manifest.scenes {
                    let file = categoryURL.deletingLastPathComponent().appendingPathComponent(path)
                    result.append(try appScene(file: file, library: dir, category: manifest.id, media: manifest.media ?? "video", assetRoot: assetRoot))
                }
            }
        }
        return result
    }

    /// Scene `id` and its asset folder, found across all libraries. Fails the test when no library holds it.
    static func appScene(_ id: String) throws -> AppScene {
        let found = try appScenes().first { $0.id == id }
        return try XCTUnwrap(found, "no scene \(id) in \(appLibraries.path)")
    }

    /// Every scene of every library in folder `ncbf` (brand, live and services plates, lower thirds, sermon covers and thumbnails).
    static func allNCBFScenes() throws -> [AppScene] {
        try appScenes(folder: "ncbf")
    }

    /// The plates the design rules were written for: categories `social`, `live` and `services` of folder `ncbf`.
    /// (The lower thirds, series covers and sermon thumbnails are designed differently and have their own checks.)
    static func allAppScenes() throws -> [AppScene] {
        try ["social", "live", "services"].flatMap { try appScenes(folder: "ncbf", category: $0) }
    }

    private static func appScene(file: URL, library: URL, category: String, media: String, assetRoot: URL) throws -> AppScene {
        let data = try Data(contentsOf: file)
        let document = try SceneDocument.decode(json: data)
        let id = try XCTUnwrap(document.id)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let folderName = (object?["assets"] as? [String: Any])?["folder"] as? String ?? id
        return AppScene(folder: library.deletingLastPathComponent().lastPathComponent, library: library.lastPathComponent,
                        category: category, media: media, id: id, file: file, document: document,
                        assets: assetRoot.appendingPathComponent(folderName, isDirectory: true))
    }
}
