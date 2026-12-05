import Foundation
import LumenComponents
import LumenEdit
import Testing
@testable import LumenControl
@testable import LumenStore

// Revise round: a duplicate shares the asset folder of its source, and `library import` marks the scenes that `scenelib` builds.

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
private let librariesRoot = repoRoot.appendingPathComponent("Libraries", isDirectory: true)

private func shippedCatalog() throws -> ComponentCatalog {
    try ComponentCatalog.decode(Data(contentsOf: repoRoot.appendingPathComponent("Packages/LumenKit/Sources/LumenEdit/Resources/components.v1.json")))
}

/// A library folder with one category `cat` and the scene `one`, whose asset folder `assets/one/Shapes` exists.
private func writeLibrary(_ id: String, withAssets: Bool) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LumenDup-\(id)-\(UUID().uuidString)", isDirectory: true)
    let scenes = folder.appendingPathComponent("categories/cat/scenes", isDirectory: true)
    try FileManager.default.createDirectory(at: scenes, withIntermediateDirectories: true)
    let assets = withAssets ? ", \"assets\": \"assets\"" : ""
    try Data("{ \"schemaVersion\": 1, \"id\": \"\(id)\", \"name\": \"\(id)\", \"categories\": [\"categories/cat/category.json\"]\(assets) }".utf8)
        .write(to: folder.appendingPathComponent("library.json"))
    try Data("{ \"schemaVersion\": 1, \"id\": \"cat\", \"name\": \"cat\", \"media\": \"image\", \"scenes\": [\"scenes/one.lumen.json\"] }".utf8)
        .write(to: folder.appendingPathComponent("categories/cat/category.json"))
    var one = testDocument()
    one.id = "one"
    try SceneCanonical.data(one).write(to: scenes.appendingPathComponent("one.lumen.json"))
    if withAssets { try FileManager.default.createDirectory(at: folder.appendingPathComponent("assets/one/Shapes"), withIntermediateDirectories: true) }
    return folder
}

private func standard(_ url: URL?) -> String? { url?.standardizedFileURL.path }

@Suite struct DuplicateSceneTests {
    private func service(_ db: SceneDatabase) -> LocalSceneService {
        LocalSceneService(store: db, catalog: testCatalog, canvas: nil, renderer: StubRenderer(), author: .agent)
    }

    @Test func aDuplicateInTheSameLibraryHasTheAssetDirectoryOfItsSource_I_APP_LIB_1() async throws {
        let folder = try writeLibrary("lib", withAssets: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: testCatalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        let service = service(db)
        let one = SceneRef(library: "lib", scene: "one")
        let copy = SceneRef(library: "lib", scene: "one-copy")
        let response = await service.run(.createScene(CreateScene(library: "lib", category: "cat", id: "one-copy", name: "Copy", from: .duplicate(one))))
        guard case .created = response else { Issue.record("expected created, got \(response)"); return }
        let stored = try await db.scene(copy)
        #expect(stored.document.assets.folder == "one")
        #expect(stored.assetDirectory != nil)
        #expect(standard(stored.assetDirectory) == standard(try await db.scene(one).assetDirectory))
        // A copy of the copy still names the first folder.
        let again = await service.run(.createScene(CreateScene(library: "lib", category: "cat", id: "one-copy-2", name: "Copy 2", from: .duplicate(copy))))
        guard case .created = again else { Issue.record("expected created, got \(again)"); return }
        #expect(try await db.scene(SceneRef(library: "lib", scene: "one-copy-2")).document.assets.folder == "one")
    }

    @Test func aDuplicateOfASceneWithNoAssetsGetsNoFolder() async throws {
        let folder = try writeLibrary("lib", withAssets: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: testCatalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        let response = await service(db).run(.createScene(CreateScene(library: "lib", category: "cat", id: "one-copy", name: "Copy", from: .duplicate(SceneRef(library: "lib", scene: "one")))))
        guard case .created = response else { Issue.record("expected created, got \(response)"); return }
        #expect(try await db.scene(SceneRef(library: "lib", scene: "one-copy")).document.assets.folder == nil)
    }

    @Test func aDuplicateInAnotherLibraryOfASceneWithAssetsIsABadRequest() async throws {
        let first = try writeLibrary("lib", withAssets: true)
        let second = try writeLibrary("other", withAssets: true)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let db = try SceneDatabase.inMemory(catalog: testCatalog)
        _ = try await db.importLibrary(from: first, author: .importer, generatedScenes: [:])
        _ = try await db.importLibrary(from: second, author: .importer, generatedScenes: [:])
        let response = await service(db).run(.createScene(CreateScene(library: "other", category: "cat", id: "moved", name: "Moved", from: .duplicate(SceneRef(library: "lib", scene: "one")))))
        guard case .failure(let failure) = response else { Issue.record("expected failure, got \(response)"); return }
        #expect(failure.code == .badRequest)
        #expect(failure.fix.contains("lib"))
    }
}

@Suite struct GeneratedSceneTests {
    /// The rule on the shipped data, for any layout: every scene of library `examples` is generated by `examples`; in library
    /// `ncbf-live` the scenes of category `overlays` are generated by `lower-thirds`; no other shipped library has a generated scene
    /// (the thumbnail, playlist, sermon-video and series-callout tools were removed on 2026-12-03).
    @Test func theShippedLibrariesMapOnlyTheScenesThatScenelibStillBuilds_I_APP_SCN_5() {
        let found = LibraryLoader.discover(in: [librariesRoot])
        #expect(!found.libraries.isEmpty)
        for library in found.libraries {
            let map = GeneratedScenes.generators(inLibraryFolder: library.folder)
            switch library.id {
            case "examples":
                #expect(Set(map.keys) == Set(library.categories.flatMap { $0.scenes.map(\.sceneID) }))
                #expect(!map.isEmpty && Set(map.values) == ["examples"])
            case "ncbf-live":
                let overlays = library.categories.first { $0.manifest.id == "overlays" }?.scenes.map(\.sceneID) ?? []
                #expect(Set(map.keys) == Set(overlays) && Set(map.values).isSubset(of: ["lower-thirds"]))
            default:
                #expect(map.isEmpty, "\(library.id): \(map)")
            }
        }
    }

    /// WAITS FOR THE DATA MOVE: the literal counts of the split (13 example scenes, 4 lower thirds).
    @Test func theShippedFoldersMapThirteenExamplesAndFourLowerThirds_I_APP_SCN_5() {
        let found = LibraryLoader.discover(in: [librariesRoot])
        func map(_ id: String) -> [String: String] {
            found.libraries.first { $0.id == id }.map { GeneratedScenes.generators(inLibraryFolder: $0.folder) } ?? [:]
        }
        #expect(map("examples").count == 13)
        #expect(map("ncbf-live").count == 4 && Set(map("ncbf-live").values) == ["lower-thirds"])
        #expect(map("ncbf-brand").isEmpty && map("ncbf-sermons").isEmpty)
    }

    @Test func anUnreadableFolderGivesAnEmptyMap() {
        #expect(GeneratedScenes.generators(inLibraryFolder: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")).isEmpty)
    }

    /// A temporary library `ncbf-live` with the page `overlays` (scene `lt`) and the page `live` (scene `welcome`), below a folder directory.
    @Test func anEditOfAnImportedGeneratedSceneReturnsTheWarning_I_APP_SCN_5() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LumenGen-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("ncbf/ncbf-live", isDirectory: true)
        let pages = ["overlays": "lt", "live": "welcome"]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{ \"schemaVersion\": 1, \"id\": \"ncbf\", \"name\": \"NCBF\" }".utf8).write(to: root.appendingPathComponent("ncbf/folder.json"))
        try Data("{ \"schemaVersion\": 1, \"id\": \"ncbf-live\", \"name\": \"Live\", \"categories\": [\"categories/live/category.json\", \"categories/overlays/category.json\"] }".utf8)
            .write(to: directory.appendingPathComponent("library.json"))
        for (page, id) in pages {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("categories/\(page)/scenes"), withIntermediateDirectories: true)
            try Data("{ \"schemaVersion\": 1, \"id\": \"\(page)\", \"name\": \"\(page)\", \"media\": \"image\", \"scenes\": [\"scenes/\(id).lumen.json\"] }".utf8)
                .write(to: directory.appendingPathComponent("categories/\(page)/category.json"))
            var document = testDocument()
            document.id = id
            try SceneCanonical.data(document).write(to: directory.appendingPathComponent("categories/\(page)/scenes/\(id).lumen.json"))
        }
        let db = try SceneDatabase.inMemory(catalog: testCatalog)
        let service = LocalSceneService(store: db, catalog: testCatalog, canvas: nil, renderer: StubRenderer(), author: .agent)
        let imported = await service.run(.library(.importFolder(path: directory.path, generatedScenes: [:])))
        guard case .library(.imported(let report)) = imported else { Issue.record("expected imported, got \(imported)"); return }
        #expect(report.issues.isEmpty)
        #expect(try await db.libraries().map(\.folderID) == ["ncbf"])

        func warnings(_ id: String) async throws -> [String] {
            let ref = SceneRef(library: "ncbf-live", scene: id)
            let stored = try await db.scene(ref)
            var meta = stored.document.meta ?? SceneMeta()
            meta.summary = "Edited"
            let edit = SceneEdit(label: "Summary", expectedDigest: stored.summary.digest, ops: [.setMeta(meta)])
            let response = await service.run(.editScene(ref: ref, edit: edit, dryRun: false))
            guard case .edit(let report) = response else { Issue.record("expected edit, got \(response)"); return ["<failure>"] }
            return report.warnings
        }
        #expect(try await warnings("lt") == [generatedSceneWarning])
        #expect(try await warnings("welcome").isEmpty)
    }
}
