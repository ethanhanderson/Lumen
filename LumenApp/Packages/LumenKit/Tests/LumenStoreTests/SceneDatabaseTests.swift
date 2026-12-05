import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// Contract tests for LumenStore. They run the real SwiftData engine (a temporary file or memory); no mocks.
// They fail (trap) until the bodies exist.

/// The components that the fixtures use: the root of `makeDocument` is a `Group`.
private let catalog = ComponentCatalog(common: [], components: [ComponentSpec(name: "Group", props: [])])

private func makeDocument(_ id: String, name: String = "Scene") -> SceneDocument {
    SceneDocument(
        id: id,
        meta: SceneMeta(name: name, summary: "A test scene.", kind: .still, tags: ["test"]),
        canvas: CanvasSettings(width: 1920, height: 1080),
        root: SceneNode(type: "Group", id: "root")
    )
}

private func makeLocation() -> StoreLocation {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LumenStoreTests-\(UUID().uuidString)")
    return StoreLocation(directory: dir)
}

private func seededWriter(_ location: StoreLocation) async throws -> SceneDatabase {
    let db = try SceneDatabase.open(location, role: .writer, catalog: catalog)
    try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
    try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
    return db
}

private func changeEdit(of document: SceneDocument, to name: String) throws -> (outcome: EditOutcome, forward: [SceneOp]) {
    let forward: [SceneOp] = [.setMeta(SceneMeta(name: name, summary: "A test scene.", kind: .still, tags: ["test"]))]
    let edit = SceneEdit(label: "Rename", expectedDigest: SceneDigest.of(document), ops: forward)
    return (try SceneEditor.apply(edit, to: document, catalog: catalog), forward)
}

@Suite struct SceneDatabaseTests {
    let ref = SceneRef(library: "lib", scene: "welcome")

    @Test func createThenReadBack() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        let document = makeDocument("welcome")
        let created = try await db.create(document, in: "lib", category: "cat", origin: .authored, author: .user)
        #expect(created.revision == 1)
        let stored = try await db.scene(ref)
        #expect(stored.document == document)
        #expect(stored.summary.digest == SceneDigest.of(document))
    }

    @Test func writeIsVisibleInSecondContainerOnSameFile_I_APP_DB_2() async throws {
        let location = makeLocation()
        let writer = try await seededWriter(location)
        _ = try await writer.create(makeDocument("welcome"), in: "lib", category: "cat", origin: .authored, author: .user)
        let reader = try SceneDatabase.open(location, role: .reader, catalog: catalog)
        let summaries = try await reader.scenes(matching: SceneQuery(library: "lib")).scenes
        #expect(summaries.map(\.ref) == [ref])
    }

    @Test func readerRejectsWrites_I_APP_DB_2() async throws {
        let location = makeLocation()
        let writer = try await seededWriter(location)
        _ = try await writer.create(makeDocument("welcome"), in: "lib", category: "cat", origin: .authored, author: .user)
        let reader = try SceneDatabase.open(location, role: .reader, catalog: catalog)
        await #expect(throws: StoreError.readOnly) { try await reader.delete(ref) }
    }

    @Test func secondWriterIsLockedWhileTheFirstIsHeld_I_APP_DB_2() throws {
        let location = makeLocation()
        let first = try SceneDatabase.open(location, role: .writer, catalog: catalog)
        #expect(throws: StoreError.locked(pid: ProcessInfo.processInfo.processIdentifier)) {
            _ = try SceneDatabase.open(location, role: .writer, catalog: catalog)
        }
        withExtendedLifetime(first) {}
    }

    @Test func closeReleasesTheWriterLockAndEndsTheDatabase_I_APP_DB_2() async throws {
        let location = makeLocation()
        let first = try SceneDatabase.open(location, role: .writer, catalog: catalog)
        await first.close()
        let second = try SceneDatabase.open(location, role: .writer, catalog: catalog)
        await #expect(throws: StoreError.closed) { _ = try await first.libraries() }
        await first.close()  // a second close is safe
        withExtendedLifetime(second) {}
    }

    @Test func scenesRejectsABadLimitOrOffset() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        for query in [SceneQuery(limit: 0), SceneQuery(limit: 501), SceneQuery(offset: -1)] {
            await #expect {
                _ = try await db.scenes(matching: query)
            } throws: { error in
                if case StoreError.badQuery = error { return true }
                return false
            }
        }
    }

    @Test func commitAddsRevisionAndBumpsDigest() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        let document = makeDocument("welcome")
        let created = try await db.create(document, in: "lib", category: "cat", origin: .authored, author: .user)
        let change = try changeEdit(of: document, to: "Renamed")
        let after = try await db.commit(change.outcome, forward: change.forward, label: "Rename", author: .agent, to: ref, expecting: created.digest)
        #expect(after.revision == 2)
        #expect(after.digest == change.outcome.digest)
        let revisions = try await db.revisions(of: ref, limit: 10)
        #expect(revisions.map(\.revision) == [2, 1])
    }

    @Test func commitRecomputesTheSummaryColumns() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        let document = makeDocument("welcome", name: "Scene")
        let created = try await db.create(document, in: "lib", category: "cat", origin: .authored, author: .user)
        #expect(try await db.summary(ref).name == "Scene")
        let change = try changeEdit(of: document, to: "Renamed")
        _ = try await db.commit(change.outcome, forward: change.forward, label: "Rename", author: .agent, to: ref, expecting: created.digest)
        #expect(try await db.summary(ref).name == "Renamed")
    }

    @Test func conflictChangesNothing_I_APP_EDIT_1() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        let document = makeDocument("welcome")
        let created = try await db.create(document, in: "lib", category: "cat", origin: .authored, author: .user)
        let change = try changeEdit(of: document, to: "Renamed")
        let stale = SceneDigest(value: "0000000000000000")
        await #expect(throws: StoreError.conflict(expected: stale, actual: created.digest)) {
            _ = try await db.commit(change.outcome, forward: change.forward, label: "Rename", author: .agent, to: ref, expecting: stale)
        }
        #expect(try await db.summary(ref) == created)
        #expect(try await db.revisions(of: ref, limit: 10).count == 1)
    }

    @Test func undoRestoresDocumentAsNewRevision() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        let document = makeDocument("welcome")
        let created = try await db.create(document, in: "lib", category: "cat", origin: .authored, author: .user)
        let change = try changeEdit(of: document, to: "Renamed")
        let after = try await db.commit(change.outcome, forward: change.forward, label: "Rename", author: .agent, to: ref, expecting: created.digest)
        let undone = try await db.undo(ref, author: .user, expecting: after.digest)
        #expect(undone.scene.document == document)
        #expect(undone.scene.summary.revision == 3)
        #expect(undone.outcome.document == document)
        #expect(undone.outcome.digest == created.digest)
        #expect(undone.outcome.digest == undone.scene.summary.digest)
        #expect(try await db.revisions(of: ref, limit: 1).first?.label == "Undo Rename")
    }

    @Test func undoWithAStaleDigestConflictsAndChangesNothing_I_APP_EDIT_1() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        let document = makeDocument("welcome")
        let created = try await db.create(document, in: "lib", category: "cat", origin: .authored, author: .user)
        let change = try changeEdit(of: document, to: "Renamed")
        let after = try await db.commit(change.outcome, forward: change.forward, label: "Rename", author: .agent, to: ref, expecting: created.digest)
        // `created.digest` is stale: the scene is at `after.digest`.
        await #expect(throws: StoreError.conflict(expected: created.digest, actual: after.digest)) {
            _ = try await db.undo(ref, author: .user, expecting: created.digest)
        }
        #expect(try await db.summary(ref) == after)
    }

    @Test func revertMakesAnEarlierDocumentCurrentAsNewRevision() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        let document = makeDocument("welcome")
        let created = try await db.create(document, in: "lib", category: "cat", origin: .authored, author: .user)
        let change = try changeEdit(of: document, to: "Renamed")
        let after = try await db.commit(change.outcome, forward: change.forward, label: "Rename", author: .agent, to: ref, expecting: created.digest)
        let reverted = try await db.revert(ref, toRevision: 1, author: .user, expecting: after.digest)
        #expect(reverted.scene.document == document)
        #expect(reverted.scene.summary.revision == 3)
        #expect(reverted.outcome.digest == created.digest)
        #expect(reverted.outcome.impact == .structure)
        // The revert has a snapshot, so it can be undone.
        let undone = try await db.undo(ref, author: .user, expecting: reverted.scene.summary.digest)
        #expect(undone.scene.document == change.outcome.document)
    }

    @Test func undoAtRevisionOneThrows() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        let created = try await db.create(makeDocument("welcome"), in: "lib", category: "cat", origin: .authored, author: .user)
        await #expect(throws: StoreError.unknownRevision(ref, 1)) { _ = try await db.undo(ref, author: .user, expecting: created.digest) }
    }

    @Test func createTwiceIsDuplicate() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        _ = try await db.create(makeDocument("welcome"), in: "lib", category: "cat", origin: .authored, author: .user)
        await #expect(throws: StoreError.duplicate(ref)) {
            _ = try await db.create(makeDocument("welcome"), in: "lib", category: "cat", origin: .authored, author: .user)
        }
    }

    @Test func resolveUsesLumenStoreOverride_I_APP_RUN_3() {
        let location = StoreLocation.resolve(environment: ["LUMEN_STORE": "/tmp/lumen-a"], bundleIdentifier: "org.ncbf.LumenTest")
        #expect(location.directory.path == "/tmp/lumen-a")
        #expect(location.storeURL.lastPathComponent == "scenes.store")
        #expect(location.lockURL.lastPathComponent == "writer.lock")
        #expect(location.socketURL.lastPathComponent == "control.sock")
    }

    @Test func resolveDefaultAndOtherBundleIdAreSeparate_I_APP_RUN_3() {
        let app = StoreLocation.resolve(environment: [:], bundleIdentifier: nil)
        let copy = StoreLocation.resolve(environment: [:], bundleIdentifier: "org.ncbf.LumenTest")
        #expect(app.directory.path.hasSuffix("Application Support/org.ncbf.Lumen/Store"))
        #expect(copy.directory.path.hasSuffix("Application Support/org.ncbf.LumenTest/Store"))
        #expect(app.socketURL != copy.socketURL)
    }

    @Test func importThenExportWritesNoFile_I_APP_DB_3() async throws {
        let folder = try writeLibraryFolder(sceneName: "Scene")
        let db = try SceneDatabase.inMemory(catalog: catalog)
        let report = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(report.created == 1)
        #expect(report.conflicts.isEmpty)
        let written = try await db.exportLibrary("lib", to: folder)
        #expect(written.isEmpty)
        #expect(try await db.drift(of: "lib", against: folder).isEmpty)
    }

    @Test func exportWritesAChangedSceneCanonicallyAndThenNoMore_I_APP_DB_3() async throws {
        let folder = try writeLibraryFolder(sceneName: "Scene")
        let db = try SceneDatabase.inMemory(catalog: catalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        let document = makeDocument("welcome")
        let change = try changeEdit(of: document, to: "Renamed")
        _ = try await db.commit(change.outcome, forward: change.forward, label: "Rename", author: .user, to: ref, expecting: SceneDigest.of(document))
        let written = try await db.exportLibrary("lib", to: folder)
        #expect(written == ["categories/cat/scenes/welcome.lumen.json"])
        #expect(try Data(contentsOf: folder.appendingPathComponent(written[0])) == SceneCanonical.data(change.outcome.document))
        #expect(try await db.exportLibrary("lib", to: folder).isEmpty)
    }

    @Test func importNeverOverwritesAStoreEdit_I_APP_DB_3() async throws {
        let folder = try writeLibraryFolder(sceneName: "Scene")
        let db = try SceneDatabase.inMemory(catalog: catalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        // The store edits the scene, and the file changes too.
        let document = makeDocument("welcome")
        let change = try changeEdit(of: document, to: "Store edit")
        _ = try await db.commit(change.outcome, forward: change.forward, label: "Rename", author: .user, to: ref, expecting: SceneDigest.of(document))
        try writeScene(makeDocument("welcome", name: "File edit"), in: folder)
        let report = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(report.conflicts == ["categories/cat/scenes/welcome.lumen.json"])
        #expect(report.created == 0 && report.updated == 0)
        #expect(try await db.summary(ref).name == "Store edit")
    }

    @Test func importUpdatesAnUntouchedSceneWithARevisionThatUndoCanReverse_I_APP_DB_3() async throws {
        let folder = try writeLibraryFolder(sceneName: "Scene")
        let db = try SceneDatabase.inMemory(catalog: catalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        try writeScene(makeDocument("welcome", name: "File edit"), in: folder)
        let report = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(report.updated == 1 && report.conflicts.isEmpty)
        let updated = try await db.summary(ref)
        #expect(updated.name == "File edit" && updated.revision == 2)
        let undone = try await db.undo(ref, author: .user, expecting: updated.digest)
        #expect(undone.scene.document == makeDocument("welcome"))
    }

    // Changed by fix 12b: a scene that the store deleted is not created again when its file changed either; the file is a conflict.
    @Test func importDoesNotCreateADeletedSceneAgainAndListsAChangedFileAsAConflict_I_APP_DB_3() async throws {
        let folder = try writeLibraryFolder(sceneName: "Scene")
        let db = try SceneDatabase.inMemory(catalog: catalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        try await db.delete(ref)
        let same = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(same.created == 0 && same.conflicts.isEmpty)
        #expect(try await db.scenes(matching: SceneQuery(library: "lib")).total == 0)
        try writeScene(makeDocument("welcome", name: "File edit"), in: folder)
        let changed = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(changed.created == 0)
        #expect(changed.conflicts == ["categories/cat/scenes/welcome.lumen.json"])
        #expect(try await db.scenes(matching: SceneQuery(library: "lib")).total == 0)
    }
}

// MARK: Library folders

/// Writes `scene` as the one scene file of the folder.
private func writeScene(_ document: SceneDocument, in folder: URL) throws {
    try SceneCanonical.data(document).write(to: folder.appendingPathComponent("categories/cat/scenes/welcome.lumen.json"))
}

/// A library folder with `library.json` (`categories` holds a real relative path), one category and one scene `welcome`.
private func writeLibraryFolder(sceneName: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LumenStoreTests-lib-\(UUID().uuidString)")
    let sceneDir = folder.appendingPathComponent("categories/cat/scenes")
    try FileManager.default.createDirectory(at: sceneDir, withIntermediateDirectories: true)
    try Data(#"{ "schemaVersion": 1, "id": "lib", "name": "Lib", "categories": ["categories/cat/category.json"] }"#.utf8)
        .write(to: folder.appendingPathComponent("library.json"))
    try Data(#"{ "schemaVersion": 1, "id": "cat", "name": "Cat", "media": "image", "scenes": ["scenes/welcome.lumen.json"] }"#.utf8)
        .write(to: folder.appendingPathComponent("categories/cat/category.json"))
    try writeScene(makeDocument("welcome", name: sceneName), in: folder)
    return folder
}
