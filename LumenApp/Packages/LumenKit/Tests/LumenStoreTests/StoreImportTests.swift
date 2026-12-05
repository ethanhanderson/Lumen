import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// The import decisions after the review: the order of categories and scenes, the place of a library, and what the store
// keeps when it moved or deleted a scene. Real SwiftData engine and real files; no mocks.

private func categoryIDs(_ db: SceneDatabase) async throws -> [String] {
    try await db.categories(in: "lib").map(\.categoryID)
}

private func sceneIDs(_ db: SceneDatabase, category: String) async throws -> [String] {
    try await db.scenes(matching: SceneQuery(library: "lib", category: category)).scenes.map(\.ref.scene)
}

private func importFolder(_ db: SceneDatabase, _ folder: URL) async throws -> ImportReport {
    try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
}

@Suite struct StoreImportTests {
    // MARK: Order

    @Test func aCategoryTakesTheOrderOfLibraryJSONAlsoWhenItsOwnFileDidNotChange() async throws {
        let a = FolderCategory("a", scenes: ["s1"])
        let b = FolderCategory("b", scenes: ["s2"])
        let folder = try writeReviseLibrary(categories: [a, b])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        #expect(try await categoryIDs(db) == ["a", "b"])

        try writeLibraryJSON(categories: [b, a], in: folder)
        let report = try await importFolder(db, folder)
        #expect(report.conflicts.isEmpty && report.created == 0 && report.updated == 0)
        #expect(try await categoryIDs(db) == ["b", "a"])
    }

    @Test func aCategoryTakesTheOrderOfLibraryJSONAlsoWhenTheStoreChangedItsScenes() async throws {
        let a = FolderCategory("a", scenes: ["s1"])
        let b = FolderCategory("b", scenes: ["s2"])
        let folder = try writeReviseLibrary(categories: [a, b])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        _ = try await db.create(reviseDocument("extra"), in: "lib", category: "a", origin: .authored, author: .user)

        try writeLibraryJSON(categories: [b, a], in: folder)
        let report = try await importFolder(db, folder)
        #expect(report.conflicts.isEmpty)
        #expect(try await categoryIDs(db) == ["b", "a"])
        #expect(try await db.categories(in: "lib").map(\.order) == [0, 1])
    }

    @Test func aStoreChangeOfTheOrderOfACategoryReachesLibraryJSONOnExport() async throws {
        let folder = try writeReviseLibrary(categories: [FolderCategory("a", scenes: ["s1"]), FolderCategory("b", scenes: ["s2"])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        try await db.upsertCategory(CategoryManifest(id: "a", name: "a", media: .image, scenes: ["scenes/s1.lumen.json"]), library: "lib", order: 7)
        let out = reviseFolder("order-out")
        defer { try? FileManager.default.removeItem(at: out) }
        let written = try await db.exportLibrary("lib", to: out)
        #expect(written.contains("library.json"))
        let manifest = try JSONDecoder().decode(LibraryManifest.self, from: Data(contentsOf: out.appendingPathComponent("library.json")))
        #expect(manifest.categories == ["categories/b/category.json", "categories/a/category.json"])
    }

    @Test func aStoreChangeOfTheOrderOfACategoryIsKeptWhenTheFilesDidNotChange() async throws {
        let folder = try writeReviseLibrary(categories: [FolderCategory("a", scenes: ["s1"]), FolderCategory("b", scenes: ["s2"])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        try await db.upsertCategory(CategoryManifest(id: "a", name: "a", media: .image, scenes: ["scenes/s1.lumen.json"]), library: "lib", order: 7)
        #expect(try await categoryIDs(db) == ["b", "a"])
        _ = try await importFolder(db, folder)
        #expect(try await categoryIDs(db) == ["b", "a"])
    }

    @Test func aCategoryFileWhoseOnlyChangeIsTheOrderOfItsScenesReordersTheScenes() async throws {
        let cat = FolderCategory("cat", scenes: ["one", "two", "three"])
        let folder = try writeReviseLibrary(categories: [cat])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        #expect(try await sceneIDs(db, category: "cat") == ["one", "two", "three"])

        var swapped = cat
        swapped.scenes = ["three", "one", "two"]
        try writeCategoryJSON(swapped, in: folder)
        let report = try await importFolder(db, folder)
        #expect(report.conflicts.isEmpty && report.created == 0 && report.updated == 0)
        #expect(try await sceneIDs(db, category: "cat") == ["three", "one", "two"])
        // The new file is the source now: an export writes nothing.
        #expect(try await db.exportLibrary("lib", to: folder).isEmpty)
    }

    @Test func aReorderIsAConflictWhenTheStoreChangedTheCategory() async throws {
        let cat = FolderCategory("cat", scenes: ["one", "two"])
        let folder = try writeReviseLibrary(categories: [cat])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        _ = try await db.create(reviseDocument("extra"), in: "lib", category: "cat", origin: .authored, author: .user)

        var swapped = cat
        swapped.scenes = ["two", "one"]
        try writeCategoryJSON(swapped, in: folder)
        let report = try await importFolder(db, folder)
        #expect(report.conflicts == ["categories/cat/category.json"])
        #expect(try await sceneIDs(db, category: "cat") == ["one", "two", "extra"])
    }

    // MARK: Places of a library

    @Test func anExternalLibraryHasTheAssetFolderThatLibraryLoaderGives() async throws {
        let folder = try writeReviseLibrary(categories: [FolderCategory("cat", scenes: ["one"])], assets: "assets")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("assets/one/Shapes"), withIntermediateDirectories: true)
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        let stored = try await db.scene(SceneRef(library: "lib", scene: "one"))
        let expected = LibraryLoader.assetDirectory(forSceneFile: folder.appendingPathComponent("categories/cat/scenes/one.lumen.json"), sceneID: "one")
        #expect(expected != nil)
        #expect(stored.assetDirectory?.standardizedFileURL.path == expected?.standardizedFileURL.path)
    }

    @Test func aSeedLibraryIsResolvedThroughTheSettingWhenTheLocationHasNoSeedFolder() async throws {
        let store = reviseFolder("seed-store")
        let seeds = reviseFolder("seeds")
        defer {
            try? FileManager.default.removeItem(at: store)
            try? FileManager.default.removeItem(at: seeds)
        }
        let folder = try writeReviseLibrary(categories: [FolderCategory("cat", scenes: ["one"])], assets: "assets", at: seeds.appendingPathComponent("mine"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("assets/one/Fonts"), withIntermediateDirectories: true)
        let expected = LibraryLoader.assetDirectory(forSceneFile: folder.appendingPathComponent("categories/cat/scenes/one.lumen.json"), sceneID: "one")
        let ref = SceneRef(library: "lib", scene: "one")

        let first = try SceneDatabase.open(StoreLocation(directory: store, seedLibrariesDirectory: seeds), role: .writer, catalog: reviseCatalog)
        _ = try await importFolder(first, folder)
        #expect(try await first.scene(ref).assetDirectory?.standardizedFileURL.path == expected?.standardizedFileURL.path)
        await first.close()

        let second = try SceneDatabase.open(StoreLocation(directory: store), role: .writer, catalog: reviseCatalog)
        let without = try await second.scene(ref)
        #expect(without.assetDirectory == nil)
        #expect(without.document == reviseDocument("one"))
        #expect(try await second.setting("seedLibrariesDirectory") == nil)

        try await second.setSetting("seedLibrariesDirectory", seeds.path)
        #expect(try await second.setting("seedLibrariesDirectory") == seeds.path)
        #expect(try await second.scene(ref).assetDirectory?.standardizedFileURL.path == expected?.standardizedFileURL.path)

        try await second.setSetting("seedLibrariesDirectory", nil)
        #expect(try await second.setting("seedLibrariesDirectory") == nil)
        #expect(try await second.scene(ref).assetDirectory == nil)
        await second.close()

        let reader = try SceneDatabase.open(StoreLocation(directory: store), role: .reader, catalog: reviseCatalog)
        await #expect(throws: StoreError.readOnly) { try await reader.setSetting("seedLibrariesDirectory", "/tmp") }
    }

    @Test func aUserLibraryHasItsAssetFolderRelativeToTheUserFolder() async throws {
        let store = reviseFolder("user-store")
        defer { try? FileManager.default.removeItem(at: store) }
        let location = StoreLocation(directory: store)
        let folder = try writeReviseLibrary(categories: [FolderCategory("cat", scenes: ["one"])], assets: "assets", at: location.userLibrariesDirectory.appendingPathComponent("mine"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("assets/one/Photos"), withIntermediateDirectories: true)
        let expected = LibraryLoader.assetDirectory(forSceneFile: folder.appendingPathComponent("categories/cat/scenes/one.lumen.json"), sceneID: "one")
        let db = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        #expect(try await db.scene(SceneRef(library: "lib", scene: "one")).assetDirectory?.standardizedFileURL.path == expected?.standardizedFileURL.path)
    }

    // MARK: What the store kept

    @Test func aSceneTheStoreMovedStaysWhereItIsWhenItsFileDidNotChangeAndIsAConflictWhenItDid() async throws {
        let a = FolderCategory("a", scenes: ["s1", "s2"])
        let folder = try writeReviseLibrary(categories: [a, FolderCategory("b", scenes: [])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        let s1 = SceneRef(library: "lib", scene: "s1")
        try await db.move(s1, toCategory: "b", index: nil)

        let same = try await importFolder(db, folder)
        #expect(same.created == 0 && same.updated == 0 && same.unchanged == 2)
        #expect(same.conflicts.isEmpty && same.issues.isEmpty)
        #expect(try await db.summary(s1).categoryID == "b")

        try writeReviseScene("s1", name: "File edit", in: a, folder: folder)
        let changed = try await importFolder(db, folder)
        #expect(changed.conflicts == ["categories/a/scenes/s1.lumen.json"])
        #expect(changed.created == 0 && changed.updated == 0)
        let summary = try await db.summary(s1)
        #expect(summary.categoryID == "b" && summary.name == "s1")
        #expect(try await sceneIDs(db, category: "a") == ["s2"])
    }

    @Test func aSceneTheStoreDeletedStaysDeletedAndAChangedFileIsAConflict() async throws {
        let a = FolderCategory("a", scenes: ["s1", "s2"])
        let folder = try writeReviseLibrary(categories: [a])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await importFolder(db, folder)
        try await db.delete(SceneRef(library: "lib", scene: "s1"))

        let same = try await importFolder(db, folder)
        #expect(same.created == 0 && same.unchanged == 2 && same.conflicts.isEmpty)

        try writeReviseScene("s1", name: "File edit", in: a, folder: folder)
        let changed = try await importFolder(db, folder)
        #expect(changed.created == 0 && changed.conflicts == ["categories/a/scenes/s1.lumen.json"])
        #expect(try await sceneIDs(db, category: "a") == ["s2"])

        // A store `create` of the scene is the way back: it removes the tombstone.
        _ = try await db.create(reviseDocument("s1"), in: "lib", category: "a", origin: .authored, author: .user)
        #expect(try await sceneIDs(db, category: "a") == ["s2", "s1"])
    }

    @Test func aCategoryThatLibraryJSONNoLongerListsStaysAndIsNotedInTheIssues() async throws {
        let a = FolderCategory("a", scenes: ["s1"])
        let b = FolderCategory("b", scenes: ["s2"])
        let folder = try writeReviseLibrary(categories: [a, b])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        let first = try await importFolder(db, folder)
        #expect(first.issues.isEmpty)

        try writeLibraryJSON(categories: [a], in: folder)
        let report = try await importFolder(db, folder)
        #expect(report.issues.count == 1 && report.issues[0].contains("lib/b"))
        #expect(try await categoryIDs(db) == ["a", "b"])
        #expect(try await sceneIDs(db, category: "b") == ["s2"])
        #expect(report.conflicts.isEmpty)
    }
}
