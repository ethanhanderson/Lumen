import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// Revise round: `assets.folder` (a duplicate shares the asset folder of its source) and the node count of a stored scene.

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
private let librariesRoot = repoRoot.appendingPathComponent("Libraries", isDirectory: true)

private func shippedCatalog() throws -> ComponentCatalog {
    let url = repoRoot.appendingPathComponent("Packages/LumenKit/Sources/LumenEdit/Resources/components.v1.json")
    return try ComponentCatalog.decode(Data(contentsOf: url))
}

private func standard(_ url: URL?) -> String? { url?.standardizedFileURL.path }

/// A library `lib` with scenes `one` and `two`; `two` uses the asset folder of `one`, which exists.
private func duplicateLibrary() throws -> URL {
    let category = FolderCategory("cat", scenes: ["one", "two"])
    let folder = try writeReviseLibrary(categories: [category], assets: "assets")
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("assets/one/Shapes"), withIntermediateDirectories: true)
    var two = reviseDocument("two")
    two.assets.folder = "one"
    try SceneCanonical.data(two).write(to: folder.appendingPathComponent(category.scenePath("two")))
    return folder
}

@Suite struct AssetFolderTests {
    @Test func aDuplicateHasTheAssetDirectoryOfItsSource_I_APP_LIB_1() async throws {
        let folder = try duplicateLibrary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        let one = try await db.scene(SceneRef(library: "lib", scene: "one"))
        let two = try await db.scene(SceneRef(library: "lib", scene: "two"))
        #expect(one.assetDirectory != nil)
        #expect(standard(two.assetDirectory) == standard(one.assetDirectory))
        #expect(two.document.assets.folder == "one")
        // The loader agrees with the store.
        let loaded = LibraryLoader.load(folder: folder).library?.categories.flatMap(\.scenes) ?? []
        let loadedTwo = loaded.first { $0.sceneID == "two" }
        #expect(standard(loadedTwo?.assetDirectory) == standard(one.assetDirectory))
    }

    @Test func theBatchReadGivesTheSameAssetDirectoryAsTheSingleRead() async throws {
        let folder = try duplicateLibrary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        let batch = try await db.encodedScenes()
        #expect(batch.count == 2)
        for item in batch {
            let single = try await db.scene(item.summary.ref)
            #expect(standard(item.assetDirectory) == standard(single.assetDirectory), "\(item.summary.ref)")
            #expect(item.assetDirectory != nil)
        }
    }

    @Test func aDuplicateSurvivesExportAndImport() async throws {
        let folder = try duplicateLibrary()
        let out = reviseFolder("dup-export")
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: out)
        }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        _ = try await db.exportLibrary("lib", to: out)
        let path = "categories/cat/scenes/two.lumen.json"
        #expect(try Data(contentsOf: out.appendingPathComponent(path)) == Data(contentsOf: folder.appendingPathComponent(path)))
        let fresh = try SceneDatabase.inMemory(catalog: reviseCatalog)
        let report = try await fresh.importLibrary(from: out, author: .importer, generatedScenes: [:])
        #expect(report.issues.isEmpty && report.conflicts.isEmpty)
        #expect(try await fresh.scene(SceneRef(library: "lib", scene: "two")).document.assets.folder == "one")
    }

    @Test func aSceneWithoutAFolderEncodesNoFolderKey() throws {
        let text = String(decoding: try SceneCanonical.data(reviseDocument("one")), as: UTF8.self)
        #expect(!text.contains("\"folder\""))
        #expect(assetFolderName(in: Data(text.utf8), sceneID: "one") == "one")
    }

    @Test func aSetAssetsEditChangesTheAssetDirectory() async throws {
        let folder = try duplicateLibrary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        let ref = SceneRef(library: "lib", scene: "two")
        let before = try await db.scene(ref)
        let edit = SceneEdit(label: "Own assets", expectedDigest: SceneDigest.of(before.document), ops: [.setAssets(SceneAssets())])
        let outcome = try SceneEditor.apply(edit, to: before.document, catalog: reviseCatalog)
        _ = try await db.commit(outcome, forward: edit.ops, label: "Own assets", author: .agent, to: ref, expecting: SceneDigest.of(before.document))
        #expect(try await db.scene(ref).assetDirectory == nil)
        #expect(outcome.inverse == [.setAssets(before.document.assets)])
    }
}

@Suite struct NodeCountTests {
    @Test("the stored node count equals the outline node count, filters included, for every shipped scene")
    func summaryAndOutlineAgree() async throws {
        let catalog = try shippedCatalog()
        let db = try SceneDatabase.inMemory(catalog: catalog)
        var checked = 0
        for library in ShippedData.libraries {
            _ = try await db.importLibrary(from: library.directory, author: .importer, generatedScenes: [:])
            for path in ShippedData.files(in: library.directory, suffix: ".lumen.json") {
                let document = try SceneStore.load(from: library.directory.appendingPathComponent(path))
                let summary = try await db.summary(SceneRef(library: library.id, scene: document.id))
                let outline = SceneOutliner.outline(of: document, catalog: catalog, detail: .concise, under: nil, depth: nil, limit: 2000)
                #expect(summary.nodeCount == outline.nodeCount, "\(library.id)/\(path)")
                checked += 1
            }
        }
        #expect(checked == ShippedData.sceneFileCount)
    }

    @Test func aFilterCountsAsANode() {
        let root = SceneNode(type: "Group", id: "root", children: [SceneNode(type: "Group", id: "a", filters: [SceneNode(type: "Blur", id: "b")])])
        let found = census(of: root)
        #expect(found.count == 3)
        #expect(found.types == ["Blur", "Group"])
    }
}
