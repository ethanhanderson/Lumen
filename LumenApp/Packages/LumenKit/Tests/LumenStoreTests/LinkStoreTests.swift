import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// Linked copies in the store (I-APP-LINK-1): a copy follows every write of its source in the same save, refuses its own edits,
// keeps its id and name, and becomes a plain scene when its source goes. Real SwiftData engine and real library folders; no mocks.

/// Two libraries imported into an in-memory store: `alpha` (assets `assets`, with an asset folder for `s1`) has the pages
/// `p` (s1, s2) and `r` (s3); `beta` has the page `q` (t1).
private struct LinkWorld {
    var db: SceneDatabase
    var alpha: URL
    var beta: URL

    func close() async {
        await db.close()
        try? FileManager.default.removeItem(at: alpha)
        try? FileManager.default.removeItem(at: beta)
    }
}

private func makeLinkWorld() async throws -> LinkWorld {
    let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
    let alpha = try writeReviseLibrary("alpha", categories: [FolderCategory("p", scenes: ["s1", "s2"]), FolderCategory("r", scenes: ["s3"])], assets: "assets")
    try FileManager.default.createDirectory(at: alpha.appendingPathComponent("assets/s1/Shapes"), withIntermediateDirectories: true)
    let beta = try writeReviseLibrary("beta", categories: [FolderCategory("q", scenes: ["t1"])], assets: "assets")
    _ = try await db.importLibrary(from: alpha, author: .importer, generatedScenes: [:])
    _ = try await db.importLibrary(from: beta, author: .importer, generatedScenes: [:])
    return LinkWorld(db: db, alpha: alpha, beta: beta)
}

private func ref(_ library: String, _ scene: String) -> SceneRef { SceneRef(library: library, scene: scene) }

/// Commits a new summary to `target`. A summary edit reaches a copy; a rename does not (a copy keeps its own name).
@discardableResult
private func commitSummary(_ db: SceneDatabase, _ target: SceneRef, _ summary: String) async throws -> SceneSummary {
    let document = try await db.scene(target).document
    let meta = SceneMeta(name: document.meta?.name ?? target.scene, summary: summary, kind: .still, tags: document.meta?.tags ?? [])
    let forward: [SceneOp] = [.setMeta(meta)]
    let digest = SceneDigest.of(document)
    let outcome = try SceneEditor.apply(SceneEdit(label: "Summary", expectedDigest: digest, ops: forward), to: document, catalog: reviseCatalog)
    return try await db.commit(outcome, forward: forward, label: "Summary", author: .user, to: target, expecting: digest)
}

@Suite struct LinkStoreTests {
    @Test func aLinkedCopyHasTheDocumentOfItsSourceWithItsOwnIDAndName_I_APP_LINK_1() async throws {
        let world = try await makeLinkWorld()
        let db = world.db
        let summary = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "alpha", category: "r", author: .user)
        #expect(summary.ref == ref("alpha", "s1-link"))
        #expect(summary.link == ref("alpha", "s1"))
        #expect(summary.revision == 1)
        let source = try await db.scene(ref("alpha", "s1")).document
        let copy = try await db.scene(ref("alpha", "s1-link")).document
        #expect(copy == SceneLink.synced(source, id: "s1-link", name: "Copy", sourceHasAssets: true))
        #expect(copy.meta?.name == "Copy")
        #expect(try await db.copies(of: ref("alpha", "s1")).map(\.ref) == [ref("alpha", "s1-link")])
        #expect(try await db.revisions(of: ref("alpha", "s1-link"), limit: 5).map(\.label) == ["Link to alpha/s1"])
        // The copy is at the end of its page.
        #expect(try await db.page("alpha/r").frames.map(\.ref.scene) == ["s3", "s1-link"])
        #expect(try await db.page("alpha/r").frames.last?.link == ref("alpha", "s1"))
        await world.close()
    }

    @Test func aCommitUndoAndRevertOfTheSourceReachTheCopyInTheSameSave() async throws {
        let world = try await makeLinkWorld()
        let db = world.db
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "beta", category: "q", author: .user)

        try await commitSummary(db, ref("alpha", "s1"), "Changed")
        var copy = try await db.scene(ref("beta", "s1-link"))
        #expect(copy.document.meta?.summary == "Changed")
        #expect(copy.document.meta?.name == "Copy")
        #expect(copy.summary.revision == 2)
        #expect(try await db.revisions(of: ref("beta", "s1-link"), limit: 1).first?.label == "Linked: Summary")

        let source = try await db.summary(ref("alpha", "s1"))
        _ = try await db.undo(ref("alpha", "s1"), author: .user, expecting: source.digest)
        copy = try await db.scene(ref("beta", "s1-link"))
        #expect(copy.document.meta?.summary == "A scene.")
        #expect(try await db.revisions(of: ref("beta", "s1-link"), limit: 1).first?.label == "Linked: Undo Summary")

        let afterUndo = try await db.summary(ref("alpha", "s1"))
        _ = try await db.revert(ref("alpha", "s1"), toRevision: 2, author: .user, expecting: afterUndo.digest)
        copy = try await db.scene(ref("beta", "s1-link"))
        #expect(copy.document.meta?.summary == "Changed")
        #expect(try await db.revisions(of: ref("beta", "s1-link"), limit: 1).first?.label == "Linked: Revert to 2")
        // A rename of the source changes no copy: the copy keeps its name, so its digest is the same.
        let renamed = try await db.scene(ref("alpha", "s1")).document
        let before = try await db.summary(ref("beta", "s1-link")).revision
        _ = try await reviseCommit(db, renamed, to: "New source name", library: "alpha")
        #expect(try await db.summary(ref("beta", "s1-link")).revision == before)
        await world.close()
    }

    @Test func aCopyRefusesItsOwnCommitUndoAndRevert() async throws {
        let world = try await makeLinkWorld()
        let db = world.db
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "alpha", category: "r", author: .user)
        try await commitSummary(db, ref("alpha", "s1"), "Changed")
        let copy = try await db.summary(ref("alpha", "s1-link"))
        let refused = StoreError.linkedCopy(ref("alpha", "s1-link"), source: ref("alpha", "s1"))
        await #expect(throws: refused) { try await commitSummary(db, ref("alpha", "s1-link"), "Mine") }
        await #expect(throws: refused) { _ = try await db.undo(ref("alpha", "s1-link"), author: .user, expecting: copy.digest) }
        await #expect(throws: refused) { _ = try await db.revert(ref("alpha", "s1-link"), toRevision: 1, author: .user, expecting: copy.digest) }
        #expect(try await db.summary(ref("alpha", "s1-link")) == copy)
        await world.close()
    }

    @Test func aLinkToACopyOrToItselfOrToATakenIDIsRefused() async throws {
        let world = try await makeLinkWorld()
        let db = world.db
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "alpha", category: "r", author: .user)
        await #expect(throws: StoreError.self) {
            _ = try await db.createLink(to: ref("alpha", "s1-link"), id: "chain", name: "Chain", in: "alpha", category: "r", author: .user)
        }
        await #expect(throws: StoreError.self) {
            _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1", name: "Self", in: "alpha", category: "r", author: .user)
        }
        await #expect(throws: StoreError.duplicate(ref("alpha", "s3"))) {
            _ = try await db.createLink(to: ref("alpha", "s1"), id: "s3", name: "Taken", in: "alpha", category: "r", author: .user)
        }
        await #expect(throws: StoreError.notFound(ref("alpha", "nope"))) {
            _ = try await db.createLink(to: ref("alpha", "nope"), id: "x", name: "X", in: "alpha", category: "r", author: .user)
        }
        #expect(try await db.page("alpha/r").frames.map(\.ref.scene) == ["s3", "s1-link"])
        await world.close()
    }

    @Test func deletingTheSourceLeavesThePlainCopyWithItsLastDocument() async throws {
        let world = try await makeLinkWorld()
        let db = world.db
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "beta", category: "q", author: .user)
        try await commitSummary(db, ref("alpha", "s1"), "Changed")
        let last = try await db.scene(ref("beta", "s1-link")).document
        try await db.delete(ref("alpha", "s1"))
        let copy = try await db.scene(ref("beta", "s1-link"))
        #expect(copy.summary.link == nil)
        #expect(copy.document == last)
        // The plain scene takes its own edits now.
        try await commitSummary(db, ref("beta", "s1-link"), "Mine")
        #expect(try await db.scene(ref("beta", "s1-link")).document.meta?.summary == "Mine")
        await world.close()
    }

    @Test func deletingThePageOfTheSourceReleasesItsCopies() async throws {
        let world = try await makeLinkWorld()
        let db = world.db
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "beta", category: "q", author: .user)
        _ = try await db.deletePage("alpha/p")
        #expect(try await db.summary(ref("beta", "s1-link")).link == nil)
        #expect(try await db.copies(of: ref("alpha", "s1")).isEmpty)
        await world.close()
    }

    @Test func unlinkEndsTheLinkAndKeepsTheSceneAndIsIdempotent() async throws {
        let world = try await makeLinkWorld()
        let db = world.db
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "alpha", category: "r", author: .user)
        let before = try await db.scene(ref("alpha", "s1-link"))
        let pageBefore = try await db.page("alpha/r").digest
        let summary = try await db.unlink(ref("alpha", "s1-link"))
        #expect(summary.link == nil)
        #expect(try await db.scene(ref("alpha", "s1-link")).document == before.document)
        #expect(try await db.summary(ref("alpha", "s1-link")).revision == before.summary.revision)
        #expect(try await db.page("alpha/r").digest == pageBefore)
        // A source write no longer reaches it.
        try await commitSummary(db, ref("alpha", "s1"), "Changed")
        #expect(try await db.scene(ref("alpha", "s1-link")).document == before.document)
        #expect(try await db.unlink(ref("alpha", "s1-link")) == summary)
        #expect(try await db.unlink(ref("alpha", "s3")).link == nil)
        await world.close()
    }

    @Test func movingThePageOfTheSourceRetargetsItsCopies() async throws {
        let world = try await makeLinkWorld()
        let db = world.db
        // One copy on another page and one copy on the moved page itself.
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "alpha", category: "r", author: .user)
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-near", name: "Near", in: "alpha", category: "p", author: .user)
        _ = try await db.movePage("alpha/p", toLibrary: "beta", index: nil)
        #expect(try await db.summary(ref("alpha", "s1-link")).link == ref("beta", "s1"))
        #expect(try await db.summary(ref("beta", "s1-near")).link == ref("beta", "s1"))
        #expect(Set(try await db.copies(of: ref("beta", "s1")).map(\.ref)) == [ref("alpha", "s1-link"), ref("beta", "s1-near")])
        try await commitSummary(db, ref("beta", "s1"), "Moved")
        #expect(try await db.scene(ref("alpha", "s1-link")).document.meta?.summary == "Moved")
        #expect(try await db.scene(ref("beta", "s1-near")).document.meta?.summary == "Moved")
        await world.close()
    }

    @Test func aCopyInAnotherLibraryHasTheAssetDirectoryOfItsSourceInBothReads() async throws {
        let world = try await makeLinkWorld()
        let db = world.db
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "beta", category: "q", author: .user)
        let source = try await db.scene(ref("alpha", "s1"))
        let copy = try await db.scene(ref("beta", "s1-link"))
        #expect(source.assetDirectory != nil)
        #expect(copy.assetDirectory?.standardizedFileURL == source.assetDirectory?.standardizedFileURL)
        #expect(copy.document.assets.folder == "s1")
        let batch = try await db.encodedScenes().first { $0.summary.ref == ref("beta", "s1-link") }
        #expect(batch?.assetDirectory?.standardizedFileURL == source.assetDirectory?.standardizedFileURL)
        await world.close()
    }
}

@Suite struct SceneLinkTests {
    @Test func syncedKeepsTheIDAndNameAndPointsAtTheAssetsOfTheSource() {
        let source = reviseDocument("src", name: "Source", summary: "S")
        let plain = SceneLink.synced(source, id: "copy", name: "Copy", sourceHasAssets: false)
        #expect(plain.id == "copy" && plain.meta?.name == "Copy" && plain.meta?.summary == "S")
        #expect(plain.assets.folder == nil)
        #expect(plain.root == source.root && plain.canvas == source.canvas)
        let withAssets = SceneLink.synced(source, id: "copy", name: "Copy", sourceHasAssets: true)
        #expect(withAssets.assets.folder == "src")
        var shared = source
        shared.assets.folder = "other"
        #expect(SceneLink.synced(shared, id: "copy", name: nil, sourceHasAssets: true).assets.folder == "other")
        #expect(SceneLink.synced(shared, id: "copy", name: nil, sourceHasAssets: true).meta?.name == "Source")
    }
}
