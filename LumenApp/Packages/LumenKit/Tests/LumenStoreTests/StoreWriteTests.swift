import Foundation
import LumenComponents
import LumenEdit
import SwiftData
import Testing

@testable import LumenStore

// The write paths after the review: rollback, scene paths, a reader's export, and the checks of `commit`, `undo`, `revert`
// and `StoreLock`. Real SwiftData engine and real files; no mocks.

private func seededDatabase() async throws -> SceneDatabase {
    let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
    try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
    try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
    return db
}

private func isInvalid(_ error: any Error) -> Bool {
    if case StoreError.invalid = error { return true }
    return false
}

@Suite struct StoreWriteTests {
    let ref = SceneRef(library: "lib", scene: "s")

    @Test func aCommitThatFailsValidationChangesNothingAndTheNextCommitHasTheNextRevision() async throws {
        let db = try await seededDatabase()
        _ = try await db.create(reviseDocument("s"), in: "lib", category: "cat", origin: .authored, author: .user)
        let first = try await reviseCommit(db, reviseDocument("s"), to: "One")
        #expect(first.summary.revision == 2)

        let broken = SceneDocument(id: "s", meta: first.document.meta, canvas: first.document.canvas, root: SceneNode(type: "Nope", id: "root"))
        let outcome = EditOutcome(document: broken, digest: SceneDigest.of(broken), inverse: [], changedNodes: [], impact: .structure)
        await #expect(performing: {
            _ = try await db.commit(outcome, forward: [], label: "Broken", author: .user, to: ref, expecting: first.summary.digest)
        }, throws: isInvalid)
        #expect(try await db.summary(ref) == first.summary)
        #expect(try await db.revisions(of: ref, limit: 10).map(\.revision) == [2, 1])
        #expect(await db.hasUnsavedChanges() == false)

        let second = try await reviseCommit(db, first.document, to: "Two")
        #expect(second.summary.revision == 3)
        #expect(try await db.revisions(of: ref, limit: 10).map(\.revision) == [3, 2, 1])
    }

    @Test func aCommitOfAnotherScenesDocumentIsInvalid() async throws {
        let db = try await seededDatabase()
        let created = try await db.create(reviseDocument("s"), in: "lib", category: "cat", origin: .authored, author: .user)
        let other = reviseDocument("other")
        let outcome = EditOutcome(document: other, digest: SceneDigest.of(other), inverse: [], changedNodes: [], impact: .structure)
        await #expect(performing: {
            _ = try await db.commit(outcome, forward: [], label: "Wrong", author: .user, to: ref, expecting: created.digest)
        }, throws: isInvalid)
        #expect(try await db.summary(ref) == created)
        #expect(await db.hasUnsavedChanges() == false)
    }

    @Test func createAndMoveBuildTheScenePathFromTheFolderOfTheCategoryFile() async throws {
        let folder = try writeReviseLibrary(categories: [FolderCategory("x", path: "cats/x/category.json", scenes: ["a"]), FolderCategory("y", path: "cats/y/category.json", scenes: [])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        let report = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(report.created == 1 && report.issues.isEmpty)
        _ = try await db.create(reviseDocument("fresh"), in: "lib", category: "x", origin: .authored, author: .user)

        let first = reviseFolder("out1")
        defer { try? FileManager.default.removeItem(at: first) }
        let written = try await db.exportLibrary("lib", to: first)
        #expect(written.contains("cats/x/scenes/fresh.lumen.json"))
        #expect(written.allSatisfy { !$0.hasPrefix("categories/") })
        #expect(try await db.drift(of: "lib", against: first).isEmpty)

        try await db.move(SceneRef(library: "lib", scene: "fresh"), toCategory: "y", index: nil)
        let second = reviseFolder("out2")
        defer { try? FileManager.default.removeItem(at: second) }
        let moved = try await db.exportLibrary("lib", to: second)
        #expect(moved.contains("cats/y/scenes/fresh.lumen.json"))
        #expect(!moved.contains("cats/x/scenes/fresh.lumen.json"))
        #expect(try await db.drift(of: "lib", against: second).isEmpty)
    }

    @Test func aReadersExportWritesFilesAndChangesNoRow() async throws {
        let location = StoreLocation(directory: reviseFolder("reader"))
        let folder = try writeReviseLibrary(categories: [FolderCategory("cat", scenes: ["one", "two"])])
        defer {
            try? FileManager.default.removeItem(at: location.directory)
            try? FileManager.default.removeItem(at: folder)
        }
        let writer = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        _ = try await writer.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        _ = try await reviseCommit(writer, reviseDocument("one"), to: "Changed")

        let reader = try SceneDatabase.open(location, role: .reader, catalog: reviseCatalog)
        let out = reviseFolder("reader-out")
        defer { try? FileManager.default.removeItem(at: out) }
        let written = try await reader.exportLibrary("lib", to: out)
        #expect(written.contains("categories/cat/scenes/one.lumen.json"))
        #expect(await reader.hasUnsavedChanges() == false)
        // The row still says "changed by the store": the writer writes the file again to another folder.
        let other = reviseFolder("writer-out")
        defer { try? FileManager.default.removeItem(at: other) }
        #expect(try await writer.exportLibrary("lib", to: other).contains("categories/cat/scenes/one.lumen.json"))
    }

    @Test func undoAndRevertRefuseAHistoryThatDoesNotLeadToItsRecordedDigest() async throws {
        let location = StoreLocation(directory: reviseFolder("history"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let writer = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        try await writer.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
        try await writer.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
        _ = try await writer.create(reviseDocument("s"), in: "lib", category: "cat", origin: .authored, author: .user)
        let changed = try await reviseCommit(writer, reviseDocument("s"), to: "One")
        await writer.close()

        // Damage the digest that revision 1 recorded, through another container.
        let schema = Schema(versionedSchema: LumenSchemaV5.self)
        let container = try ModelContainer(for: schema, migrationPlan: LumenMigrationPlan.self, configurations: ModelConfiguration(schema: schema, url: location.storeURL))
        let context = ModelContext(container)
        let rows = try context.fetch(RevisionRecord.at(sceneKey: "lib/s", revision: 1))
        rows.first?.digest = "0000000000000000"
        try context.save()

        let again = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        await #expect(performing: { _ = try await again.undo(ref, author: .user, expecting: changed.summary.digest) }, throws: { error in
            if case StoreError.io = error { return true }
            return false
        })
        await #expect(performing: { _ = try await again.revert(ref, toRevision: 1, author: .user, expecting: changed.summary.digest) }, throws: { error in
            if case StoreError.io = error { return true }
            return false
        })
        #expect(try await again.summary(ref) == changed.summary)
        #expect(await again.hasUnsavedChanges() == false)
    }

    @Test func theLockFileHoldsOneFixedWidthPidLine() throws {
        let url = reviseFolder("lock").appendingPathComponent("writer.lock")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let lock = try StoreLock.acquire(at: url)
        let bytes = try Data(contentsOf: url)
        #expect(bytes.count == StoreLock.pidLineWidth)
        #expect(Array(bytes) == StoreLock.pidLine(lock.pid))
        #expect(String(decoding: bytes, as: UTF8.self) == String(format: "%010d\n", lock.pid))
        #expect(StoreLock.pidLine(7) == Array("0000000007\n".utf8))
        #expect(throws: StoreError.locked(pid: lock.pid)) { _ = try StoreLock.acquire(at: url) }
        lock.release()
    }
}
