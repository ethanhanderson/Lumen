import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// Read and history paths of the store: `scenes(matching:)` filters, the order of `libraries()`, `changes(after:)`,
// and the canonical export. Real SwiftData engine; no mocks.

private let catalog = ComponentCatalog(common: [], components: [ComponentSpec(name: "Group", props: []), ComponentSpec(name: "Text", props: [])])

private func makeDocument(_ id: String, name: String, summary: String = "A scene.", kind: SceneMeta.Kind = .still, tags: [String] = [], withText: Bool = false) -> SceneDocument {
    SceneDocument(
        id: id,
        meta: SceneMeta(name: name, summary: summary, kind: kind, tags: tags),
        canvas: CanvasSettings(width: 1920, height: 1080),
        root: SceneNode(type: "Group", id: "root", children: withText ? [SceneNode(type: "Text", id: "title")] : [])
    )
}

private func tempFolder(_ label: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("LumenStoreRead-\(label)-\(UUID().uuidString)", isDirectory: true)
}

/// Library `beta` (order 0) with category `b1`, and library `alpha` (order 1) with categories `a1` and `a2`.
/// Scenes: alpha/a1: s1 s2 s3; alpha/a2: s4; beta/b1: s5.
private func seed(_ db: SceneDatabase) async throws {
    try await db.upsertLibrary(LibraryManifest(id: "alpha", name: "Alpha", categories: ["categories/a1/category.json", "categories/a2/category.json"], order: 1), rootKind: "user", assetRoot: "alpha")
    try await db.upsertLibrary(LibraryManifest(id: "beta", name: "Beta", categories: ["categories/b1/category.json"], order: 0), rootKind: "user", assetRoot: "beta")
    try await db.upsertCategory(CategoryManifest(id: "a1", name: "A1", media: .image, scenes: []), library: "alpha", order: 0)
    try await db.upsertCategory(CategoryManifest(id: "a2", name: "A2", media: .image, scenes: []), library: "alpha", order: 1)
    try await db.upsertCategory(CategoryManifest(id: "b1", name: "B1", media: .image, scenes: []), library: "beta", order: 0)
    let scenes: [(SceneDocument, String, String)] = [
        (makeDocument("s1", name: "Sunrise Banner", tags: ["red", "wide"], withText: true), "alpha", "a1"),
        (makeDocument("s2", name: "Night", kind: .live, tags: ["wide"]), "alpha", "a1"),
        (makeDocument("s3", name: "Sunset", summary: "Warm evening colors.", tags: ["Red"], withText: true), "alpha", "a1"),
        (makeDocument("s4", name: "Plain"), "alpha", "a2"),
        (makeDocument("s5", name: "Banner Two", tags: ["red"]), "beta", "b1")
    ]
    for (document, library, category) in scenes {
        _ = try await db.create(document, in: library, category: category, origin: .authored, author: .user)
    }
}

private func ids(_ query: SceneQuery, in db: SceneDatabase) async throws -> [String] {
    try await db.scenes(matching: query).scenes.map(\.ref.description)
}

@Suite struct SceneDatabaseReadTests {
    @Test func librariesComeByOrderThenID() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await seed(db)
        let libraries = try await db.libraries()
        #expect(libraries.map(\.id) == ["beta", "alpha"])
        #expect(libraries.map(\.sceneCount) == [1, 4])
    }

    @Test func scenesComeInLibraryCategoryAndSceneOrder() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await seed(db)
        #expect(try await ids(SceneQuery(), in: db) == ["beta/s5", "alpha/s1", "alpha/s2", "alpha/s3", "alpha/s4"])
    }

    @Test func scenesFilterByLibraryCategoryKindTagAndComponent() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await seed(db)
        #expect(try await ids(SceneQuery(library: "alpha"), in: db) == ["alpha/s1", "alpha/s2", "alpha/s3", "alpha/s4"])
        #expect(try await ids(SceneQuery(category: "a2"), in: db) == ["alpha/s4"])
        #expect(try await ids(SceneQuery(library: "beta", category: "a1"), in: db).isEmpty)
        #expect(try await ids(SceneQuery(kind: .live), in: db) == ["alpha/s2"])
        #expect(try await ids(SceneQuery(tag: "red"), in: db) == ["beta/s5", "alpha/s1", "alpha/s3"])
        #expect(try await ids(SceneQuery(tag: "wide"), in: db) == ["alpha/s1", "alpha/s2"])
        #expect(try await ids(SceneQuery(usesComponent: "Text"), in: db) == ["alpha/s1", "alpha/s3"])
        #expect(try await ids(SceneQuery(library: "beta", usesComponent: "Text"), in: db).isEmpty)
    }

    @Test func scenesFilterByTextWords() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await seed(db)
        #expect(try await ids(SceneQuery(text: "banner"), in: db) == ["beta/s5", "alpha/s1"])
        #expect(try await ids(SceneQuery(text: "BANNER sunrise"), in: db) == ["alpha/s1"])
        #expect(try await ids(SceneQuery(text: "evening"), in: db) == ["alpha/s3"])
        #expect(try await ids(SceneQuery(text: "wide"), in: db) == ["alpha/s1", "alpha/s2"])
        #expect(try await ids(SceneQuery(text: "s4"), in: db) == ["alpha/s4"])
        #expect(try await ids(SceneQuery(text: "banner night"), in: db).isEmpty)
    }

    @Test func limitAndOffsetPageTheResultAndTotalCountsEveryMatch() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        try await seed(db)
        let first = try await db.scenes(matching: SceneQuery(limit: 2))
        #expect(first.scenes.map(\.ref.description) == ["beta/s5", "alpha/s1"] && first.total == 5)
        let second = try await db.scenes(matching: SceneQuery(limit: 2, offset: 2))
        #expect(second.scenes.map(\.ref.description) == ["alpha/s2", "alpha/s3"] && second.total == 5)
        let last = try await db.scenes(matching: SceneQuery(limit: 2, offset: 4))
        #expect(last.scenes.map(\.ref.description) == ["alpha/s4"] && last.total == 5)
        let beyond = try await db.scenes(matching: SceneQuery(limit: 2, offset: 9))
        #expect(beyond.scenes.isEmpty && beyond.total == 5)
        let filtered = try await db.scenes(matching: SceneQuery(tag: "red", limit: 1))
        #expect(filtered.scenes.count == 1 && filtered.total == 3)
    }

    @Test func changesReportCreatedChangedMovedAndDeletedAcrossContainers() async throws {
        let location = StoreLocation(directory: tempFolder("changes"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let writer = try SceneDatabase.open(location, role: .writer, catalog: catalog)
        try await seed(writer)
        let reader = try SceneDatabase.open(location, role: .reader, catalog: catalog)

        let start = try await reader.changes(after: nil)
        #expect(Set(start.changes.filter { $0.kind == .created }.map(\.ref.description)) == ["alpha/s1", "alpha/s2", "alpha/s3", "alpha/s4", "beta/s5"])
        #expect(try await reader.changes(after: start.token).changes.isEmpty)
        #expect(try await writer.changes(after: start.token).changes.isEmpty)

        let document = makeDocument("s1", name: "Sunrise Banner", tags: ["red", "wide"], withText: true)
        let edit = SceneEdit(label: "Rename", expectedDigest: SceneDigest.of(document), ops: [.setMeta(SceneMeta(name: "Renamed", summary: "A scene.", kind: .still, tags: ["red", "wide"]))])
        let outcome = try SceneEditor.apply(edit, to: document, catalog: catalog)
        let s1 = SceneRef(library: "alpha", scene: "s1")
        let committed = try await writer.commit(outcome, forward: edit.ops, label: "Rename", author: .user, to: s1, expecting: SceneDigest.of(document))
        try await writer.move(SceneRef(library: "alpha", scene: "s2"), toCategory: "a2", index: nil)
        try await writer.delete(SceneRef(library: "alpha", scene: "s3"))
        _ = try await writer.create(makeDocument("s6", name: "Six"), in: "alpha", category: "a1", origin: .authored, author: .user)

        let seen = try await reader.changes(after: start.token)
        let byRef = Dictionary(uniqueKeysWithValues: seen.changes.map { ($0.ref.description, $0) })
        #expect(seen.changes.count == 4)
        #expect(byRef["alpha/s1"]?.kind == .changed && byRef["alpha/s1"]?.digest == committed.digest && byRef["alpha/s1"]?.revision == 2)
        #expect(byRef["alpha/s2"]?.kind == .moved)
        #expect(byRef["alpha/s3"]?.kind == .deleted && byRef["alpha/s3"]?.digest == nil)
        #expect(byRef["alpha/s6"]?.kind == .created)
        // The token of one container works in the other, and it makes the next call empty.
        #expect(try await reader.changes(after: seen.token).changes.isEmpty)
        #expect(try await writer.changes(after: seen.token).changes.isEmpty)
        #expect(try await writer.changes(after: start.token).changes.count == 4)
    }

    @Test func changesGivesATokenThatSurvivesAnEmptyStore() async throws {
        let db = try SceneDatabase.inMemory(catalog: catalog)
        let first = try await db.changes(after: nil)
        #expect(first.changes.isEmpty)
        #expect(try await db.changes(after: first.token).changes.isEmpty)
    }

    @Test func aCanonicalExportDecodesToTheStoredDocumentsAndChangesNoRow_I_APP_DB_3() async throws {
        let folder = try writeLibraryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: catalog)
        let report = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(report.created == 2 && report.issues.isEmpty)
        let out = tempFolder("canonical")
        defer { try? FileManager.default.removeItem(at: out) }
        let written = try await db.exportLibrary("lib", to: out, canonical: true)
        #expect(written.sorted() == ["categories/cat/category.json", "categories/cat/scenes/one.lumen.json", "categories/cat/scenes/two.lumen.json", "library.json"])
        for name in ["one", "two"] {
            let data = try Data(contentsOf: out.appendingPathComponent("categories/cat/scenes/\(name).lumen.json"))
            let stored = try await db.scene(SceneRef(library: "lib", scene: name)).document
            #expect(try SceneCanonical.decode(data) == stored)
            #expect(data == (try SceneCanonical.data(stored)))
        }
        // The source fields did not change: the file with the odd bytes is still the source, and the library is not in drift.
        #expect(try await db.drift(of: "lib", against: folder).isEmpty)
        #expect(try await db.exportLibrary("lib", to: folder).isEmpty)
        let original = try Data(contentsOf: folder.appendingPathComponent("categories/cat/scenes/one.lumen.json"))
        #expect(original != (try SceneCanonical.data(try await db.scene(SceneRef(library: "lib", scene: "one")).document)))
    }
}

/// A library folder whose scene `one` is NOT in canonical form (compact JSON), so a normal export keeps its bytes.
private func writeLibraryFolder() throws -> URL {
    let folder = tempFolder("lib")
    let dir = folder.appendingPathComponent("categories/cat/scenes")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(#"{ "schemaVersion": 1, "id": "lib", "name": "Lib", "categories": ["categories/cat/category.json"] }"#.utf8)
        .write(to: folder.appendingPathComponent("library.json"))
    try Data(#"{ "schemaVersion": 1, "id": "cat", "name": "Cat", "media": "image", "scenes": ["scenes/one.lumen.json", "scenes/two.lumen.json"] }"#.utf8)
        .write(to: folder.appendingPathComponent("categories/cat/category.json"))
    let one = try SceneCanonical.data(makeDocument("one", name: "One"))
    let compact = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: one), options: [])
    try compact.write(to: dir.appendingPathComponent("one.lumen.json"))
    try SceneCanonical.data(makeDocument("two", name: "Two")).write(to: dir.appendingPathComponent("two.lumen.json"))
    return folder
}
