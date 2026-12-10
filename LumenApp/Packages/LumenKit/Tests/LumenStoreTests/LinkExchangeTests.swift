import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// Linked copies through export and import (I-APP-LINK-1): `category.json` holds the `links` map, an import restores the links, and
// the import syncs a copy whose source is in the store. Real SwiftData engine and real folders; no mocks.

private func ref(_ library: String, _ scene: String) -> SceneRef { SceneRef(library: library, scene: scene) }

private func categoryJSON(_ folder: URL, _ category: String) throws -> [String: Any] {
    let data = try Data(contentsOf: folder.appendingPathComponent("categories/\(category)/category.json"))
    return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
}

@Suite struct LinkExchangeTests {
    @Test func anExportWritesTheLinksMapAndAnImportRestoresTheLinks() async throws {
        let alpha = try writeReviseLibrary("alpha", categories: [FolderCategory("p", scenes: ["s1"])])
        let beta = try writeReviseLibrary("beta", categories: [FolderCategory("q", scenes: ["t1"])])
        let outAlpha = reviseFolder("link-out-alpha")
        let outBeta = reviseFolder("link-out-beta")
        defer { for url in [alpha, beta, outAlpha, outBeta] { try? FileManager.default.removeItem(at: url) } }

        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: alpha, author: .importer, generatedScenes: [:])
        _ = try await db.importLibrary(from: beta, author: .importer, generatedScenes: [:])
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "beta", category: "q", author: .user)
        _ = try await db.exportLibrary("alpha", to: outAlpha, canonical: true)
        _ = try await db.exportLibrary("beta", to: outBeta, canonical: true)
        await db.close()

        // Only the category with a copy has the map; the other has no `links` key.
        #expect(try categoryJSON(outBeta, "q")["links"] as? [String: String] == ["s1-link": "alpha/s1"])
        #expect(try categoryJSON(outAlpha, "p")["links"] == nil)

        // A new store imports the copy first, then the source: the link waits, then syncs.
        let fresh = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await fresh.importLibrary(from: outBeta, author: .importer, generatedScenes: [:])
        #expect(try await fresh.summary(ref("beta", "s1-link")).link == ref("alpha", "s1"))
        _ = try await fresh.importLibrary(from: outAlpha, author: .importer, generatedScenes: [:])
        #expect(try await fresh.copies(of: ref("alpha", "s1")).map(\.ref) == [ref("beta", "s1-link")])
        // The restored link works: a source edit reaches the copy, and the copy refuses its own edit.
        let source = try await fresh.scene(ref("alpha", "s1")).document
        var meta = source.meta ?? SceneMeta(kind: .still)
        meta.summary = "After import"
        let forward: [SceneOp] = [.setMeta(meta)]
        let outcome = try SceneEditor.apply(SceneEdit(label: "Edit", expectedDigest: SceneDigest.of(source), ops: forward), to: source, catalog: reviseCatalog)
        _ = try await fresh.commit(outcome, forward: forward, label: "Edit", author: .user, to: ref("alpha", "s1"), expecting: SceneDigest.of(source))
        let copy = try await fresh.scene(ref("beta", "s1-link"))
        #expect(copy.document.meta?.summary == "After import")
        #expect(copy.document.meta?.name == "Copy")
        await #expect(throws: StoreError.linkedCopy(ref("beta", "s1-link"), source: ref("alpha", "s1"))) {
            _ = try await fresh.undo(ref("beta", "s1-link"), author: .user, expecting: copy.summary.digest)
        }
        await fresh.close()
    }

    @Test func anUnlinkedCopyExportsWithNoLinksKey() async throws {
        let alpha = try writeReviseLibrary("alpha", categories: [FolderCategory("p", scenes: ["s1"])])
        let out = reviseFolder("link-out-unlinked")
        defer { for url in [alpha, out] { try? FileManager.default.removeItem(at: url) } }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: alpha, author: .importer, generatedScenes: [:])
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "alpha", category: "p", author: .user)
        _ = try await db.unlink(ref("alpha", "s1-link"))
        _ = try await db.exportLibrary("alpha", to: out, canonical: true)
        #expect(try categoryJSON(out, "p")["links"] == nil)
        #expect((try categoryJSON(out, "p")["scenes"] as? [String])?.count == 2)
        await db.close()
    }

    @Test func aReimportOfAnUnchangedLibraryWithLinksChangesNothing() async throws {
        let alpha = try writeReviseLibrary("alpha", categories: [FolderCategory("p", scenes: ["s1"])])
        let out = reviseFolder("link-out-same")
        defer { for url in [alpha, out] { try? FileManager.default.removeItem(at: url) } }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: alpha, author: .importer, generatedScenes: [:])
        _ = try await db.createLink(to: ref("alpha", "s1"), id: "s1-link", name: "Copy", in: "alpha", category: "p", author: .user)
        _ = try await db.exportLibrary("alpha", to: out, canonical: true)
        let before = try await db.summary(ref("alpha", "s1-link"))
        _ = try await db.importLibrary(from: out, author: .importer, generatedScenes: [:])
        let after = try await db.summary(ref("alpha", "s1-link"))
        #expect(after.link == ref("alpha", "s1"))
        #expect(after.revision == before.revision && after.digest == before.digest)
        await db.close()
    }
}
