import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// More tests for the page layout of the store: the order of the frames after a move and a delete, and the timing of the page reads
// on the real libraries. Real SwiftData engine and real files; the shipped libraries are read only.

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
private let librariesRoot = repoRoot.appendingPathComponent("Libraries", isDirectory: true)

private func sized(_ id: String, width: Int = 1920, height: Int = 1080) -> SceneDocument {
    SceneDocument(
        id: id,
        meta: SceneMeta(name: id, summary: "A scene.", kind: .still, tags: ["test"]),
        canvas: CanvasSettings(width: width, height: height),
        root: SceneNode(type: "Group", id: "root")
    )
}

private func tempFolder(_ label: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("LumenPlace-\(label)-\(UUID().uuidString)", isDirectory: true)
}

/// A store with the category `a` (scenes a1 ... a3 at 1920 x 1080).
private func threeFrames() async throws -> SceneDatabase {
    let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
    try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/a/category.json"]), rootKind: "user", assetRoot: "lib")
    try await db.upsertCategory(CategoryManifest(id: "a", name: "A", media: .image, scenes: []), library: "lib", order: 0)
    for id in ["a1", "a2", "a3"] { _ = try await db.create(sized(id), in: "lib", category: "a", origin: .authored, author: .user) }
    return db
}

@Suite struct StorePageLayoutTests {
    @Test("moving a scene inside its category reorders the frames; deleting the last scene of a page gives an empty page")
    func moveInsideAndDeleteLast() async throws {
        let db = try await threeFrames()
        let before = try await db.page("lib/a")
        try await db.move(SceneRef(library: "lib", scene: "a3"), toCategory: "a", index: 0)
        let moved = try await db.page("lib/a")
        #expect(moved.frames.map(\.ref.scene) == ["a3", "a1", "a2"])
        // The first frame is always at (0, 0): the layout follows the order.
        #expect(moved.frames[0].rect.x == 0 && moved.frames[0].rect.y == 0)
        #expect(moved.digest != before.digest)
        for id in ["a1", "a2", "a3"] { try await db.delete(SceneRef(library: "lib", scene: id)) }
        let empty = try await db.page("lib/a")
        #expect(empty.frames.isEmpty && empty.bounds == nil)
        _ = try await db.create(sized("n1"), in: "lib", category: "a", origin: .authored, author: .user)
        #expect(try await db.page("lib/a").frames.count == 1)
    }

    @Test("page and pages from a fresh container on the real libraries: time")
    func pageTimings() async throws {
        let catalog = try ComponentCatalog.decode(Data(contentsOf: repoRoot.appendingPathComponent("Packages/LumenKit/Sources/LumenEdit/Resources/components.v1.json")))
        let location = StoreLocation(directory: tempFolder("timing"), seedLibrariesDirectory: librariesRoot)
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let writer = try SceneDatabase.open(location, role: .writer, catalog: catalog)
        let shipped = ShippedData.libraries
        for library in shipped {
            _ = try await writer.importLibrary(from: library.directory, author: .importer, generatedScenes: [:])
        }
        // The first page of the first library, in the order of the loader.
        let libraryID = try #require(shipped.first).id
        let first = try #require(shipped.first)
        let firstPage = try #require(LibraryLoader.load(folder: first.directory).library?.categories.first)
        let pageKey = "\(libraryID)/\(firstPage.manifest.id)"
        await writer.close()
        let clock = ContinuousClock()
        var single: [Duration] = []
        var whole: [Duration] = []
        for _ in 0..<10 {
            let fresh = try SceneDatabase.open(location, role: .reader, catalog: catalog)
            single.append(try await clock.measure { _ = try await fresh.page(pageKey) })
            await fresh.close()
            let again = try SceneDatabase.open(location, role: .reader, catalog: catalog)
            whole.append(try await clock.measure { _ = try await again.pages(in: libraryID) })
            await again.close()
        }
        print("TIMING page(\(pageKey)) from a fresh container: \(single.map(\.description))")
        print("TIMING pages(in: \(libraryID)) from a fresh container: \(whole.map(\.description))")
        // The budgets are 10 ms and 30 ms alone; a parallel test run on a busy machine needs room, so the bound here is 5 times that.
        #expect(single.min() ?? .zero < .milliseconds(50))
        #expect(whole.min() ?? .zero < .milliseconds(150))
    }
}
