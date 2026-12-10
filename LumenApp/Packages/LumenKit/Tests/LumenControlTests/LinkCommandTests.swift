import Foundation
import LumenComponents
import LumenEdit
import Testing
@testable import LumenControl
@testable import LumenStore

// The commands of linked copies (I-APP-LINK-1): `scene.create` with `from.link`, `scene.organize` with `unlink`, the refused edit of a
// copy, and the events of a source edit. Real in-memory store and real library folders; no canvas.

/// A library folder `lib` with one category `cat` and the scene `one` (a `Text` node `title`).
private func writeLinkLibrary() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LumenLink-\(UUID().uuidString)", isDirectory: true)
    let scenes = folder.appendingPathComponent("categories/cat/scenes", isDirectory: true)
    try FileManager.default.createDirectory(at: scenes, withIntermediateDirectories: true)
    try Data("{ \"schemaVersion\": 1, \"id\": \"lib\", \"name\": \"lib\", \"categories\": [\"categories/cat/category.json\"] }".utf8)
        .write(to: folder.appendingPathComponent("library.json"))
    try Data("{ \"schemaVersion\": 1, \"id\": \"cat\", \"name\": \"cat\", \"media\": \"image\", \"scenes\": [\"scenes/one.lumen.json\"] }".utf8)
        .write(to: folder.appendingPathComponent("categories/cat/category.json"))
    var one = testDocument()
    one.id = "one"
    try SceneCanonical.data(one).write(to: scenes.appendingPathComponent("one.lumen.json"))
    return folder
}

private let one = SceneRef(library: "lib", scene: "one")
private let copy = SceneRef(library: "lib", scene: "one-link")

private func retitle(_ ref: SceneRef, _ text: String) -> ControlRequest {
    .editScene(ref: ref, edit: SceneEdit(label: "Retitle", expectedDigest: nil, ops: [.setProps(node: "title", props: ["text": .string(text)])]), dryRun: false)
}

/// A store with `lib/one` and its linked copy `lib/one-link`, and a service on it.
private func linkedService() async throws -> (SceneDatabase, LocalSceneService, URL) {
    let folder = try writeLinkLibrary()
    let db = try SceneDatabase.inMemory(catalog: testCatalog)
    _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
    let service = LocalSceneService(store: db, catalog: testCatalog, canvas: nil, renderer: StubRenderer(), author: .agent)
    let response = await service.run(.createScene(CreateScene(library: "lib", category: "cat", id: "one-link", name: "Linked", from: .link(one))))
    guard case .created(let summary) = response else { throw ControlFailure(code: .internalError, message: "expected created, got \(response)", fix: "") }
    #expect(summary.link == one)
    return (db, service, folder)
}

@Suite struct LinkCommandTests {
    @Test func theDecodersReadFromLinkAndTheUnlinkAction() throws {
        let create = try Decoders.sceneCreate(.object([
            "library": .string("lib"), "category": .string("cat"), "id": .string("x"), "name": .string("X"), "from": .object(["link": .string("lib/one")])
        ]))
        #expect(create == .createScene(CreateScene(library: "lib", category: "cat", id: "x", name: "X", from: .link(one))))
        #expect(throws: ControlFailure.self) {
            try Decoders.sceneCreate(.object([
                "library": .string("lib"), "category": .string("cat"), "id": .string("x"), "name": .string("X"), "from": .object(["link": .string("nope")])
            ]))
        }
        #expect(try Decoders.sceneOrganize(.object(["action": .string("unlink"), "ref": .string("lib/one")])) == .organize(.unlink(one)))
        #expect(ControlRequest.organize(.unlink(one)).mutates)
    }

    @Test func aLinkWithOpsIsABadRequestAndChangesNothing() async throws {
        let (db, service, folder) = try await linkedService()
        defer { try? FileManager.default.removeItem(at: folder) }
        let spec = CreateScene(library: "lib", category: "cat", id: "two", name: "Two", from: .link(one), ops: [.setProps(node: "title", props: ["text": .string("X")])])
        guard case .failure(let failure) = await service.run(.createScene(spec)) else { Issue.record("expected failure"); return }
        #expect(failure.code == .badRequest)
        await #expect(throws: StoreError.self) { _ = try await db.summary(SceneRef(library: "lib", scene: "two")) }
        await db.close()
    }

    @Test func anEditOfACopyIsRefusedWithAFixThatNamesTheSource() async throws {
        let (db, service, folder) = try await linkedService()
        defer { try? FileManager.default.removeItem(at: folder) }
        let digest = try await db.summary(copy).digest
        for request in [retitle(copy, "Mine"), ControlRequest.undo(ref: copy, expectedDigest: digest, revision: nil)] {
            guard case .failure(let failure) = await service.run(request) else { Issue.record("expected failure for \(request)"); continue }
            #expect(failure.code == .invalid)
            #expect(failure.fix.contains("lib/one"))
            #expect(failure.fix.contains("unlink"))
        }
        await db.close()
    }

    @Test func anEditOfTheSourceEmitsTheSourceThenTheCopy() async throws {
        let (db, service, folder) = try await linkedService()
        defer { try? FileManager.default.removeItem(at: folder) }
        var events = service.events().makeAsyncIterator()
        guard case .edit = await service.run(retitle(one, "Changed")) else { Issue.record("expected edit"); return }
        guard case .sceneChanged(let first, _, _, _)? = await events.next() else { Issue.record("expected sceneChanged"); return }
        guard case .sceneChanged(let second, let digest, let revision, _)? = await events.next() else { Issue.record("expected sceneChanged"); return }
        #expect(first == one)
        #expect(second == copy)
        let stored = try await db.summary(copy)
        #expect(stored.digest == digest && stored.revision == revision)
        #expect(try await db.scene(copy).document.root.children.first?.props["text"] == .string("Changed"))
        // An undo of the source also reaches the copy.
        let sourceDigest = try await db.summary(one).digest
        guard case .edit = await service.run(.undo(ref: one, expectedDigest: sourceDigest, revision: nil)) else { Issue.record("expected undo"); return }
        #expect(try await db.scene(copy).document.root.children.first?.props["text"] == .string("Hello"))
        await db.close()
    }

    @Test func unlinkEndsTheLinkAndTheSceneTakesEditsAgain() async throws {
        let (db, service, folder) = try await linkedService()
        defer { try? FileManager.default.removeItem(at: folder) }
        var events = service.events().makeAsyncIterator()
        guard case .organized = await service.run(.organize(.unlink(copy))) else { Issue.record("expected organized"); return }
        guard case .sceneChanged(let ref, _, _, _)? = await events.next() else { Issue.record("expected sceneChanged"); return }
        #expect(ref == copy)
        #expect(try await db.summary(copy).link == nil)
        guard case .edit = await service.run(retitle(copy, "Mine")) else { Issue.record("expected edit"); return }
        // A second unlink is not an error.
        guard case .organized = await service.run(.organize(.unlink(copy))) else { Issue.record("expected organized"); return }
        await db.close()
    }
}
