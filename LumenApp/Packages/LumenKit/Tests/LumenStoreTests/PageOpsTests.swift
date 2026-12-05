import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// `movePage` and `deletePage` (I-APP-DB-4, I-APP-DB-3): a page moves to another library with every scene, its history and its file
// bytes. Real SwiftData engine on a file store with a second (reader) container for the history; real library folders.

/// Two libraries on disk, imported into a file store: `alpha` has the pages `p` (s1, s2) and `r` (s3); `beta` has the page `q` (t1).
private struct World {
    var writer: SceneDatabase
    var reader: SceneDatabase
    var location: StoreLocation
    var alpha: URL
    var beta: URL

    func close() async {
        await writer.close()
        await reader.close()
        try? FileManager.default.removeItem(at: location.directory)
        try? FileManager.default.removeItem(at: alpha)
        try? FileManager.default.removeItem(at: beta)
    }
}

private func makeWorld() async throws -> World {
    let location = StoreLocation(directory: reviseFolder("pageops"))
    let writer = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
    let alpha = try writeReviseLibrary("alpha", categories: [FolderCategory("p", scenes: ["s1", "s2"]), FolderCategory("r", scenes: ["s3"])], assets: "assets")
    let beta = try writeReviseLibrary("beta", categories: [FolderCategory("q", scenes: ["t1"])], assets: "assets")
    _ = try await writer.importLibrary(from: alpha, author: .importer, generatedScenes: [:])
    _ = try await writer.importLibrary(from: beta, author: .importer, generatedScenes: [:])
    let reader = try SceneDatabase.open(location, role: .reader, catalog: reviseCatalog)
    return World(writer: writer, reader: reader, location: location, alpha: alpha, beta: beta)
}

private func ref(_ library: String, _ scene: String) -> SceneRef { SceneRef(library: library, scene: scene) }

@Suite struct MovePageTests {
    @Test func aMovedPageKeepsItsCategoryItsScenesTheirOrderDocumentsDigestsAndRevisions() async throws {
        let world = try await makeWorld()
        let db = world.writer
        // `s1` gets a second revision, so the history has something to carry.
        let first = try await db.scene(ref("alpha", "s1"))
        let edited = try await reviseCommit(db, first.document, to: "Renamed", library: "alpha")
        let before = [try await db.scene(ref("alpha", "s1")), try await db.scene(ref("alpha", "s2"))]
        let revisions = try await db.revisions(of: ref("alpha", "s1"), limit: 10)

        let moves = try await db.movePage("alpha/p", toLibrary: "beta", index: 0)
        #expect(moves == [SceneMove(from: ref("alpha", "s1"), to: ref("beta", "s1")), SceneMove(from: ref("alpha", "s2"), to: ref("beta", "s2"))])
        // Old addresses are gone, new addresses hold the same scenes.
        await #expect(throws: StoreError.notFound(ref("alpha", "s1"))) { _ = try await db.scene(ref("alpha", "s1")) }
        for (index, id) in ["s1", "s2"].enumerated() {
            let after = try await db.scene(ref("beta", id))
            #expect(after.document == before[index].document)
            #expect(after.summary.digest == before[index].summary.digest)
            #expect(after.summary.revision == before[index].summary.revision)
            #expect(after.summary.order == before[index].summary.order)
            #expect(after.summary.categoryID == "p")
            #expect(after.summary.updatedAt == before[index].summary.updatedAt)
        }
        #expect(try await db.scene(ref("beta", "s1")).document == edited.document)
        #expect(try await db.revisions(of: ref("beta", "s1"), limit: 10) == revisions)
        #expect(try await db.revisions(of: ref("beta", "s2"), limit: 10).map(\.revision) == [1])
        // The page is in the target at `index`; the source keeps its other page.
        #expect(try await db.categories(in: "beta").map { "\($0.categoryID):\($0.order):\($0.sceneCount)" } == ["p:0:2", "q:1:1"])
        #expect(try await db.categories(in: "alpha").map(\.categoryID) == ["r"])
        #expect(try await db.page("beta/p").frames.map(\.ref) == [ref("beta", "s1"), ref("beta", "s2")])
        await #expect(throws: StoreError.unknownCategory("p")) { _ = try await db.page("alpha/p") }
        #expect(try await db.libraries().map(\.sceneCount) == [1, 3])
        await world.close()
    }

    @Test func aMovedPageExportsItsFilesAtTheSamePathsWithTheSameBytes_I_APP_DB_3() async throws {
        let world = try await makeWorld()
        _ = try await world.writer.movePage("alpha/p", toLibrary: "beta", index: nil)
        let out = reviseFolder("moved-out")
        defer { try? FileManager.default.removeItem(at: out) }
        _ = try await world.writer.exportLibrary("beta", to: out)
        for path in ["categories/p/category.json", "categories/p/scenes/s1.lumen.json", "categories/p/scenes/s2.lumen.json", "categories/q/category.json", "categories/q/scenes/t1.lumen.json"] {
            let source = path.hasPrefix("categories/p") ? world.alpha : world.beta
            #expect(try Data(contentsOf: out.appendingPathComponent(path)) == Data(contentsOf: source.appendingPathComponent(path)), "\(path)")
        }
        // The `library.json` of the target lists the new page after the old ones, in the order of the pages.
        let library = try JSONDecoder().decode(LibraryManifest.self, from: Data(contentsOf: out.appendingPathComponent("library.json")))
        #expect(library.categories == ["categories/q/category.json", "categories/p/category.json"])
        // The old library no longer lists it, and writes no file for its scenes.
        let alphaOut = reviseFolder("alpha-out")
        defer { try? FileManager.default.removeItem(at: alphaOut) }
        _ = try await world.writer.exportLibrary("alpha", to: alphaOut)
        #expect(ShippedData.files(in: alphaOut, suffix: ".lumen.json") == ["categories/r/scenes/s3.lumen.json"])
        #expect(try JSONDecoder().decode(LibraryManifest.self, from: Data(contentsOf: alphaOut.appendingPathComponent("library.json"))).categories == ["categories/r/category.json"])
        await world.close()
    }

    @Test func undoAndRevertWorkOnAMovedScene_I_APP_EDIT_2() async throws {
        let world = try await makeWorld()
        let db = world.writer
        let original = try await db.scene(ref("alpha", "s1"))
        let edited = try await reviseCommit(db, original.document, to: "Renamed", library: "alpha")
        _ = try await db.movePage("alpha/p", toLibrary: "beta", index: nil)
        let moved = ref("beta", "s1")
        let undone = try await db.undo(moved, author: .user, expecting: edited.summary.digest)
        #expect(undone.scene.document == original.document)
        #expect(undone.scene.summary.revision == 3)
        let reverted = try await db.revert(moved, toRevision: 2, author: .user, expecting: undone.scene.summary.digest)
        #expect(reverted.scene.document == edited.document)
        #expect(try await db.revisions(of: moved, limit: 10).map(\.revision) == [4, 3, 2, 1])
        // A commit on the moved scene works with the new ref and does not touch the old one.
        let again = try await reviseCommit(db, reverted.scene.document, to: "Again", library: "beta")
        #expect(again.summary.ref == moved && again.summary.revision == 5)
        await world.close()
    }

    @Test func changesAfterAMoveReportEachOldRefDeletedAndEachNewRefCreatedAndLibrariesChanged() async throws {
        let world = try await makeWorld()
        let start = try await world.reader.changeSet(after: nil)
        #expect(start.librariesChanged)
        let quiet = try await world.reader.changeSet(after: start.token)
        #expect(quiet.changes.isEmpty && !quiet.librariesChanged)
        _ = try await world.writer.movePage("alpha/p", toLibrary: "beta", index: nil)
        let seen = try await world.reader.changeSet(after: start.token)
        #expect(!seen.reset && seen.librariesChanged)
        let deleted = seen.changes.filter { $0.kind == .deleted }.map(\.ref.description).sorted()
        let created = seen.changes.filter { $0.kind == .created }
        #expect(deleted == ["alpha/s1", "alpha/s2"])
        #expect(created.map(\.ref.description).sorted() == ["beta/s1", "beta/s2"])
        let summary = try await world.writer.summary(ref("beta", "s1"))
        #expect(created.first { $0.ref == ref("beta", "s1") }?.digest == summary.digest)
        #expect(created.first { $0.ref == ref("beta", "s1") }?.revision == summary.revision)
        #expect(seen.changes.count == 4)
        await world.close()
    }

    @Test func changesAfterADeletePageReportEachSceneDeletedAndLibrariesChanged() async throws {
        let world = try await makeWorld()
        let start = try await world.reader.changeSet(after: nil)
        _ = try await world.writer.deletePage("alpha/p")
        let seen = try await world.reader.changeSet(after: start.token)
        #expect(seen.librariesChanged)
        #expect(seen.changes.map(\.kind) == [.deleted, .deleted])
        #expect(seen.changes.map(\.ref.description).sorted() == ["alpha/s1", "alpha/s2"])
        await world.close()
    }

    @Test func aWriteThatThrowsChangesNothingNeitherRowsNorHistory() async throws {
        let world = try await makeWorld()
        let db = world.writer
        // `beta` gets a category `p` of its own and, on another page, the scene id `s2`: two reasons a move of `alpha/p` can fail.
        try await db.upsertCategory(CategoryManifest(id: "s", name: "S", media: .image, scenes: []), library: "beta", order: 5)
        _ = try await db.create(reviseDocument("s2"), in: "beta", category: "s", origin: .authored, author: .user)
        let start = try await world.reader.changeSet(after: nil)
        let before = try await storeShape(db)

        await #expect(throws: StoreError.duplicate(ref("beta", "s2"))) { try await db.movePage("alpha/p", toLibrary: "beta", index: nil) }
        await #expect(throws: StoreError.unknownCategory("nope")) { try await db.movePage("alpha/nope", toLibrary: "beta", index: nil) }
        await #expect(throws: StoreError.unknownCategory("no-slash")) { try await db.movePage("no-slash", toLibrary: "beta", index: nil) }
        await #expect(throws: StoreError.unknownLibrary("nope")) { try await db.movePage("alpha/p", toLibrary: "nope", index: nil) }
        await #expect(throws: StoreError.unknownCategory("nope")) { try await db.deletePage("alpha/nope") }
        await #expect(throws: StoreError.unknownCategory("zzz")) { try await db.deletePage("zzz") }
        // A page with the same id in the target.
        try await db.upsertCategory(CategoryManifest(id: "r", name: "R", media: .image, scenes: []), library: "beta", order: 6)
        let withR = try await storeShape(db)
        let afterR = try await world.reader.changeSet(after: start.token)
        await #expect(throws: StoreError.pageExists("beta/r")) { try await db.movePage("alpha/r", toLibrary: "beta", index: nil) }
        #expect(try await storeShape(db) == withR)
        #expect(await db.hasUnsavedChanges() == false)
        // The failed calls wrote no history: the reader sees the same changes as before the last failed call.
        #expect(try await world.reader.changeSet(after: start.token).changes == afterR.changes)
        #expect(Array(withR.prefix(before.count)).count == before.count)
        #expect(try await db.scenes(matching: SceneQuery(library: "alpha")).total == 3)
        await world.close()
    }

    @Test func aCategoryWithTheSameSourcePathInTheTargetIsAPageThatExistsAlready() async throws {
        let world = try await makeWorld()
        // `beta` has a category `x` whose file is `categories/p/category.json`, the path that `alpha/p` uses.
        let other = try writeReviseLibrary("gamma", categories: [FolderCategory("x", path: "categories/p/category.json", scenes: ["g1"])], assets: "assets")
        defer { try? FileManager.default.removeItem(at: other) }
        _ = try await world.writer.importLibrary(from: other, author: .importer, generatedScenes: [:])
        let before = try await storeShape(world.writer)
        await #expect(throws: StoreError.pageExists("gamma/p")) { try await world.writer.movePage("alpha/p", toLibrary: "gamma", index: nil) }
        #expect(try await storeShape(world.writer) == before)
        await world.close()
    }

    @Test func movingAPageToItsOwnLibraryOnlyChangesItsPlace() async throws {
        let world = try await makeWorld()
        let before = try await world.writer.page("alpha/p")
        #expect(try await world.writer.movePage("alpha/p", toLibrary: "alpha", index: 1).isEmpty)
        #expect(try await world.writer.categories(in: "alpha").map(\.categoryID) == ["r", "p"])
        #expect(try await world.writer.page("alpha/p").frames == before.frames)
        #expect(try await world.writer.revisions(of: ref("alpha", "s1"), limit: 5).map(\.revision) == [1])
        await world.close()
    }

    @Test func indexPlacesThePageAndTheOrdersAreNumberedAgain() async throws {
        let world = try await makeWorld()
        try await world.writer.upsertCategory(CategoryManifest(id: "q2", name: "Q2", media: .image, scenes: []), library: "beta", order: 1)
        try await world.writer.movePage("alpha/p", toLibrary: "beta", index: 1)
        #expect(try await world.writer.categories(in: "beta").map { "\($0.categoryID):\($0.order)" } == ["q:0", "p:1", "q2:2"])
        // An index past the end puts the page last; a negative one first.
        try await world.writer.movePage("alpha/r", toLibrary: "beta", index: 99)
        #expect(try await world.writer.categories(in: "beta").map(\.categoryID) == ["q", "p", "q2", "r"])
        try await world.writer.movePage("beta/q2", toLibrary: "alpha", index: -3)
        #expect(try await world.writer.categories(in: "alpha").map(\.categoryID) == ["q2"])
        await world.close()
    }

    @Test func aMovedSceneIsNotCreatedAgainByAnImportOfTheOldLibraryAndAMoveBackRestoresTheAddresses() async throws {
        let world = try await makeWorld()
        _ = try await world.writer.movePage("alpha/p", toLibrary: "beta", index: nil)
        // The old directory still lists `p`: the tombstones keep the scenes out; the page comes back empty.
        let report = try await world.writer.importLibrary(from: world.alpha, author: .importer, generatedScenes: [:])
        #expect(report.created == 0 && report.updated == 0 && report.conflicts.isEmpty)
        #expect(report.unchanged == 3)
        await #expect(throws: StoreError.notFound(ref("alpha", "s1"))) { _ = try await world.writer.scene(ref("alpha", "s1")) }
        #expect(try await world.writer.categories(in: "alpha").map(\.sceneCount) == [0, 1])
        // Moving the page back removes the tombstones of the old addresses.
        _ = try await world.writer.deletePage("alpha/p")
        _ = try await world.writer.movePage("beta/p", toLibrary: "alpha", index: 0)
        #expect(try await world.writer.scene(ref("alpha", "s1")).summary.revision == 1)
        let again = try await world.writer.importLibrary(from: world.alpha, author: .importer, generatedScenes: [:])
        #expect(again.created == 0 && again.conflicts.isEmpty && again.unchanged == 3)
        await world.close()
    }

    @Test func aMovedGeneratedSceneKeepsItsOrigin() async throws {
        let world = try await makeWorld()
        let other = try writeReviseLibrary("delta", categories: [FolderCategory("g", scenes: ["gen1"])])
        defer { try? FileManager.default.removeItem(at: other) }
        _ = try await world.writer.importLibrary(from: other, author: .importer, generatedScenes: ["gen1": "lower-thirds"])
        _ = try await world.writer.movePage("delta/g", toLibrary: "beta", index: nil)
        #expect(try await world.writer.summary(ref("beta", "gen1")).origin == .generated(by: "lower-thirds"))
        await world.close()
    }
}

@Suite struct DeletePageTests {
    @Test func aDeletedPageRemovesTheCategoryAndEverySceneWithItsRevisions_I_APP_DB_3() async throws {
        let world = try await makeWorld()
        let db = world.writer
        _ = try await reviseCommit(db, try await db.scene(ref("alpha", "s1")).document, to: "Renamed", library: "alpha")
        let removed = try await db.deletePage("alpha/p")
        #expect(removed == [ref("alpha", "s1"), ref("alpha", "s2")])
        await #expect(throws: StoreError.notFound(ref("alpha", "s1"))) { _ = try await db.scene(ref("alpha", "s1")) }
        await #expect(throws: StoreError.notFound(ref("alpha", "s2"))) { _ = try await db.revisions(of: ref("alpha", "s2"), limit: 3) }
        #expect(try await db.categories(in: "alpha").map(\.categoryID) == ["r"])
        #expect(try await db.libraries().map(\.sceneCount) == [1, 1])
        #expect(try await db.scene(ref("alpha", "s3")).summary.categoryID == "r")
        // Every row of the page is gone: blobs and revisions too (a scene with the same id can be created again with revision 1).
        let created = try await db.create(reviseDocument("s1"), in: "alpha", category: "r", origin: .authored, author: .user)
        #expect(created.revision == 1)
        #expect(try await db.revisions(of: ref("alpha", "s1"), limit: 5).map(\.revision) == [1])
        await world.close()
    }

    @Test func aDeletedPageLeavesTheTombstonesThatDeleteWritesAndTheLibraryJsonLosesThePage() async throws {
        let world = try await makeWorld()
        _ = try await world.writer.deletePage("alpha/p")
        let report = try await world.writer.importLibrary(from: world.alpha, author: .importer, generatedScenes: [:])
        #expect(report.created == 0 && report.conflicts.isEmpty && report.unchanged == 3)
        await #expect(throws: StoreError.notFound(ref("alpha", "s2"))) { _ = try await world.writer.scene(ref("alpha", "s2")) }
        let out = reviseFolder("delete-out")
        defer { try? FileManager.default.removeItem(at: out) }
        _ = try await world.writer.deletePage("alpha/p")
        _ = try await world.writer.exportLibrary("alpha", to: out)
        #expect(ShippedData.files(in: out, suffix: ".lumen.json") == ["categories/r/scenes/s3.lumen.json"])
        await world.close()
    }
}
