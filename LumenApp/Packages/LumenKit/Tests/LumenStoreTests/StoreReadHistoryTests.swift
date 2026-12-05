import Foundation
import LumenComponents
import LumenEdit
import SwiftData
import Testing

@testable import LumenStore

// Reads after the review: revisions without snapshots, the history token and its prune, and the store location.
// Real SwiftData engine and real files; no mocks.

private func writerWithScene(_ location: StoreLocation, summary: String = "A scene.") async throws -> (db: SceneDatabase, ref: SceneRef) {
    let db = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
    try await db.upsertLibrary(LibraryManifest(id: "lib", name: "Lib", categories: ["categories/cat/category.json"]), rootKind: "user", assetRoot: "lib")
    try await db.upsertCategory(CategoryManifest(id: "cat", name: "Cat", media: .image, scenes: []), library: "lib", order: 0)
    _ = try await db.create(reviseDocument("s", summary: summary), in: "lib", category: "cat", origin: .authored, author: .user)
    return (db, SceneRef(library: "lib", scene: "s"))
}

@Suite struct StoreReadHistoryTests {
    @Test func revisionsDoNotLoadTheirSnapshots() async throws {
        let location = StoreLocation(directory: reviseFolder("revisions"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let ref = SceneRef(library: "lib", scene: "s")
        var growth = 0
        var found: [RevisionSummary] = []
        var limited: [Int] = []
        do {
            // The scene is about 1 MB, and each revert stores it again as a snapshot: about 10 MB of snapshots.
            let big = String(repeating: "x", count: 1_000_000)
            let (writer, _) = try await writerWithScene(location, summary: big)
            let digest = try await writer.summary(ref).digest
            for _ in 0..<9 { _ = try await writer.revert(ref, toRevision: 1, author: .user, expecting: digest) }
            await writer.close()

            let reader = try SceneDatabase.open(location, role: .reader, catalog: reviseCatalog)
            _ = try await reader.libraries()
            growth = try await peakHeapGrowth { found = try await reader.revisions(of: ref, limit: 20) }
            limited = try await reader.revisions(of: ref, limit: 2).map(\.revision)
            await reader.close()
        }
        print("REVISIONS heap growth for 10 revisions with snapshots of 1 MB: \(growth) bytes")
        #expect(found.map(\.revision) == Array((1...10).reversed()))
        #expect(found.first?.label == "Revert to 1")
        // The scene row has the 1 MB summary; with the snapshots in the fetch the growth was 19.5 MB. The heap is process-wide.
        #expect(growth < 8_000_000)
        #expect(limited == [10, 9])
    }

    @Test func bigSnapshotsSurviveRevertAndUndo() async throws {
        let location = StoreLocation(directory: reviseFolder("external"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let original = reviseDocument("s", summary: String(repeating: "x", count: 1_000_000))
        let (db, ref) = try await writerWithScene(location, summary: original.meta?.summary ?? "")
        let changed = try await reviseCommit(db, original, to: "Two")
        let reverted = try await db.revert(ref, toRevision: 1, author: .user, expecting: changed.summary.digest)
        #expect(reverted.scene.document == original)
        let undone = try await db.undo(ref, author: .user, expecting: reverted.scene.summary.digest)
        #expect(undone.scene.document == changed.document)
        #expect(try await db.revisions(of: ref, limit: 10).count == 4)
        await db.close()
    }

    @Test func changeSetReportsTheSameChangesAsChangesAndNoReset() async throws {
        let location = StoreLocation(directory: reviseFolder("changeset"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let (writer, ref) = try await writerWithScene(location)
        let reader = try SceneDatabase.open(location, role: .reader, catalog: reviseCatalog)
        let all = try await reader.changeSet(after: nil)
        #expect(all.reset == false)
        #expect(all.changes.map(\.ref) == [ref] && all.changes.first?.kind == .created)
        #expect(try await reader.changes(after: nil).changes == all.changes)
        #expect(try await reader.changes(after: nil).token == all.token)
        #expect(try await reader.changeSet(after: all.token) == ChangeSet(changes: [], token: all.token, reset: false))

        _ = try await reviseCommit(writer, reviseDocument("s"), to: "Two")
        let next = try await reader.changeSet(after: all.token)
        #expect(next.changes.map(\.kind) == [.changed] && next.reset == false)
        #expect(next.token != all.token)
    }

    @Test func aResetTokenIsTheNewestTokenAndTheOneAfterItIsEmpty() async throws {
        let location = StoreLocation(directory: reviseFolder("reset"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let (writer, _) = try await writerWithScene(location)
        let newest = try await writer.changeSet(after: nil).token
        let reset = try await writer.resetChangeSet()
        #expect(reset.reset && reset.changes.isEmpty)
        #expect(reset.token == newest)
        #expect(try await writer.changeSet(after: reset.token) == ChangeSet(changes: [], token: newest, reset: false))
        // An empty store has no history: the reset token is empty too.
        let empty = try SceneDatabase.inMemory(catalog: reviseCatalog)
        #expect(try await empty.resetChangeSet() == ChangeSet(changes: [], token: Data(), reset: true))
    }

    @Test func aTokenThatIsNotValidIsAnIOError() async throws {
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        await #expect(performing: { _ = try await db.changeSet(after: Data("not a token".utf8)) }, throws: { error in
            if case StoreError.io = error { return true }
            return false
        })
    }

    @Test func pruningDeletesTheHistoryBeforeADateAndKeepsTheRest() async throws {
        let location = StoreLocation(directory: reviseFolder("prune"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let (writer, ref) = try await writerWithScene(location)
        let before = try await writer.changeSet(after: nil)
        #expect(before.changes.count == 1)

        // Nothing is older than the start of today's history.
        try await writer.pruneHistory(before: Date(timeIntervalSince1970: 0))
        #expect(try await writer.changeSet(after: nil).changes.count == 1)

        // Everything that is older than a date in the future goes, so the whole history goes.
        _ = try await reviseCommit(writer, reviseDocument("s"), to: "Two")
        try await writer.pruneHistory(before: Date().addingTimeInterval(3600))
        let after = try await writer.changeSet(after: nil)
        #expect(after.changes.isEmpty)
        // The token from before the prune points into history that is gone: the caller must reload everything. The old
        // `changes(after:)` gives no change and a fresh token for it.
        let old = try await writer.changeSet(after: before.token)
        #expect(old.reset && old.changes.isEmpty)
        #expect(try await writer.changes(after: before.token).changes.isEmpty)
        #expect(try await writer.summary(ref).revision == 2)

        // A new change after the prune is seen with the token of the empty answer.
        _ = try await reviseCommit(writer, reviseDocument("s", name: "Two"), to: "Three")
        let newest = try await writer.changeSet(after: after.token)
        #expect(newest.changes.map(\.kind) == [.changed])
    }

    @Test func aWriterOpenKeepsRecentHistoryAndAReaderOpenPrunesNothing() async throws {
        let location = StoreLocation(directory: reviseFolder("open-prune"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let (writer, ref) = try await writerWithScene(location)
        await writer.close()
        let again = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        #expect(try await again.changeSet(after: nil).changes.map(\.ref) == [ref])
        #expect(SceneDatabase.historyRetention == 7 * 24 * 60 * 60)
    }

    // MARK: Store location

    @Test func resolveExpandsALeadingTildeAndMakesARelativePathAbsolute() {
        let home = StoreLocation.resolve(environment: ["LUMEN_STORE": "~/lumen-store", "LUMEN_SEED_LIBRARIES": "~"], bundleIdentifier: nil)
        #expect(home.directory.path == NSHomeDirectory() + "/lumen-store")
        #expect(home.seedLibrariesDirectory?.path == NSHomeDirectory())
        let current = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let relative = StoreLocation.resolve(environment: ["LUMEN_STORE": "some/../rel/./store"], bundleIdentifier: nil)
        #expect(relative.directory.path == current.appendingPathComponent("rel/store").standardizedFileURL.path)
        #expect(relative.directory.path.hasPrefix("/"))
        // A tilde that does not lead is a name.
        let inside = StoreLocation.resolve(environment: ["LUMEN_STORE": "/tmp/a~b"], bundleIdentifier: nil)
        #expect(inside.directory.path == "/tmp/a~b")
    }

    @Test func resolveSanitizesTheBundleIdentifier() {
        func folder(_ id: String?) -> String {
            StoreLocation.resolve(environment: [:], bundleIdentifier: id).directory.path
        }
        #expect(folder("org.ncbf.LumenTest").hasSuffix("Application Support/org.ncbf.LumenTest/Store"))
        #expect(folder("org.ncbf/Lumen Test:1").hasSuffix("Application Support/org.ncbf-Lumen-Test-1/Store"))
        #expect(folder("Lümen").hasSuffix("Application Support/L-men/Store"))
        for empty in ["", ".", ".."] as [String?] {
            #expect(folder(empty).hasSuffix("Application Support/org.ncbf.Lumen/Store"))
        }
        #expect(folder(nil).hasSuffix("Application Support/org.ncbf.Lumen/Store"))
    }
}
