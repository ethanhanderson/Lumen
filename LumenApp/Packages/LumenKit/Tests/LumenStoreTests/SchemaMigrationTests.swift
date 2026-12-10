import Foundation
import LumenComponents
import LumenEdit
import SwiftData
import Testing

@testable import LumenStore

// The migrations V2 to V3, V3 to V4 and V4 to V5 (`LumenMigrationPlan`, `MigrationStage.lightweight(fromVersion:toVersion:)`, doc page
// /documentation/swiftdata/migrationstage/lightweight(fromversion:toversion:)): real SwiftData files that an older schema wrote.
// Real engine, real file; no mocks. The fixtures are built from `SchemaV2.swift` and `SchemaV3.swift`, frozen copies of those models.

@Suite struct SchemaMigrationTests {
    @Test func aVersion2StoreWithPlacesAndACanvasFileOpensAsVersion3AndReadsItsPage() async throws {
        let location = StoreLocation(directory: reviseFolder("migrate2"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        let first = reviseDocument("s1", name: "First")
        let second = reviseDocument("s2", name: "Second")

        // Write with version 2 only, with the places and the `canvas.json` fields that version 3 no longer has.
        do {
            let schema = Schema(versionedSchema: LumenSchemaV2.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: location.storeURL))
            let context = ModelContext(container)
            let library = LumenSchemaV2.LibraryRecord(
                id: "lib", name: "Lib", summary: "", symbol: "", order: 0, assetsFolder: nil, assetRoot: "lib", rootKind: "user",
                sourcePath: "library.json", sourceText: nil, sourceDigest: nil
            )
            library.canvasText = Data(#"{"schemaVersion":1,"pages":[]}"#.utf8)
            library.canvasDigest = "abc123"
            context.insert(library)
            context.insert(LumenSchemaV2.CategoryRecord(
                key: "lib/cat", libraryID: "lib", categoryID: "cat", name: "Cat", summary: "", symbol: "", media: "image", order: 0,
                sourcePath: "categories/cat/category.json", sourceText: nil, sourceDigest: nil
            ))
            let now = Date()
            for (index, document) in [first, second].enumerated() {
                let scene = LumenSchemaV2.SceneRecord(
                    key: "lib/\(document.id)", libraryID: "lib", categoryID: "cat", sceneID: document.id, order: index,
                    name: document.meta?.name ?? document.id, summary: "A scene.", kind: "still", tags: [], width: 1920, height: 1080,
                    fps: 30, duration: 0, originGenerator: nil, digest: SceneDigest.of(document).value, revision: 1,
                    sourcePath: "categories/cat/scenes/\(document.id).lumen.json", sourceDigest: nil, sourceKept: false,
                    componentTypes: ["Group"], nodeCount: 1, createdAt: now, updatedAt: now
                )
                if index == 0 {
                    scene.frameX = 5000
                    scene.frameY = 700
                }
                context.insert(scene)
                context.insert(LumenSchemaV2.SceneBlobRecord(key: "lib/\(document.id)", document: try SceneCanonical.data(document), sourceText: nil))
            }
            try context.save()
        }

        let db = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        #expect(try await db.scene(SceneRef(library: "lib", scene: "s1")).document == first)
        #expect(try await db.scene(SceneRef(library: "lib", scene: "s2")).document == second)
        let page = try await db.page("lib/cat")
        #expect(page.frames.map(\.ref.scene) == ["s1", "s2"])
        // The stored place (5000, 700) is gone: the grid is computed.
        let expected = PageLayout.automatic(
            [FrameSize(sceneID: "s1", width: 1920, height: 1080), FrameSize(sceneID: "s2", width: 1920, height: 1080)],
            aspect: PageLayout.defaultAspect
        )
        #expect(page.frames.map(\.rect) == expected.map(\.rect))
        #expect(page.frames[0].rect.x == 0 && page.frames[0].rect.y == 0)
        // A write works after the migration, and the export writes no canvas.json.
        _ = try await db.create(reviseDocument("s3"), in: "lib", category: "cat", origin: .authored, author: .user)
        #expect(try await db.page("lib/cat").frames.count == 3)
        let out = reviseFolder("migrate2-out")
        defer { try? FileManager.default.removeItem(at: out) }
        // A verification export: it changes no row of the library (the V2 fixture container of this test is still alive in this process,
        // and a write to a `LibraryRecord` row would reach its stale context).
        #expect(!(try await db.exportLibrary("lib", to: out, canonical: true)).contains("canvas.json"))
        await db.close()
    }

    @Test func theMigrationPlanListsVersions2To5AndThreeLightweightStages() {
        #expect(LumenMigrationPlan.schemas.map { $0.versionIdentifier } == [Schema.Version(2, 0, 0), Schema.Version(3, 0, 0), Schema.Version(4, 0, 0), Schema.Version(5, 0, 0)])
        #expect(LumenMigrationPlan.stages.count == 3)
    }

    @Test func aVersion4StoreOpensAsVersion5WithNoLinksAndTakesALink_I_APP_LINK_1() async throws {
        let location = StoreLocation(directory: reviseFolder("migrate4"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        let documents = [reviseDocument("s1", name: "First"), reviseDocument("s2", name: "Second")]

        // Write with version 4 only: no `linkSource`.
        do {
            let schema = Schema(versionedSchema: LumenSchemaV4.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: location.storeURL))
            let context = ModelContext(container)
            context.insert(LumenSchemaV4.LibraryRecord(
                id: "lib", name: "Lib", summary: "", symbol: "folder", order: 0, assetsFolder: nil, assetRoot: "lib", rootKind: "user",
                sourcePath: "library.json", sourceText: nil, sourceDigest: nil
            ))
            context.insert(LumenSchemaV4.CategoryRecord(
                key: "lib/a", libraryID: "lib", categoryID: "a", name: "A", summary: "", symbol: "", media: "image", order: 0,
                sourcePath: "categories/a/category.json", sourceText: nil, sourceDigest: nil
            ))
            let now = Date()
            for (index, document) in documents.enumerated() {
                let key = "lib/\(document.id)"
                let data = try SceneCanonical.data(document)
                context.insert(LumenSchemaV4.SceneRecord(
                    key: key, libraryID: "lib", categoryID: "a", sceneID: document.id, order: index,
                    name: document.meta?.name ?? document.id, summary: "A scene.", kind: "still", tags: ["test"], width: 1920, height: 1080,
                    fps: 30, duration: 0, originGenerator: nil, digest: SceneDigest.of(document).value, revision: 1,
                    sourcePath: "categories/a/scenes/\(document.id).lumen.json", sourceDigest: nil, sourceKept: false,
                    componentTypes: ["Group"], nodeCount: 1, createdAt: now, updatedAt: now
                ))
                context.insert(LumenSchemaV4.SceneBlobRecord(key: key, document: data, sourceText: nil))
                context.insert(LumenSchemaV4.RevisionRecord(
                    sceneKey: key, revision: 1, digest: SceneDigest.of(document).value, label: "Import", author: "importer", date: now, opCount: 0,
                    forward: Data("[]".utf8), inverse: Data("[]".utf8), hasSnapshot: true
                ))
                context.insert(LumenSchemaV4.RevisionBlobRecord(sceneKey: key, revision: 1, snapshot: data))
            }
            try context.save()
        }

        let db = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        for document in documents { #expect(try await db.scene(SceneRef(library: "lib", scene: document.id)).document == document) }
        #expect(try await db.scenes(matching: SceneQuery()).scenes.allSatisfy { $0.link == nil })
        let copy = try await db.createLink(to: SceneRef(library: "lib", scene: "s1"), id: "s1-link", name: "Copy", in: "lib", category: "a", author: .user)
        #expect(copy.link == SceneRef(library: "lib", scene: "s1"))
        await db.close()

        let again = try SceneDatabase.open(location, role: .reader, catalog: reviseCatalog)
        #expect(try await again.summary(SceneRef(library: "lib", scene: "s1-link")).link == SceneRef(library: "lib", scene: "s1"))
        await again.close()
    }

    @Test func aVersion3StoreOpensAsVersion4ReadsEverythingHasNoFolderAndTakesFolderWrites() async throws {
        let location = StoreLocation(directory: reviseFolder("migrate3"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        let documents = [reviseDocument("s1", name: "First"), reviseDocument("s2", name: "Second"), reviseDocument("s3", name: "Third")]
        let categories = ["s1": "a", "s2": "a", "s3": "b"]

        // Write with version 3 only: no `FolderRecord`, no `folderID`.
        do {
            let schema = Schema(versionedSchema: LumenSchemaV3.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: location.storeURL))
            let context = ModelContext(container)
            context.insert(LumenSchemaV3.LibraryRecord(
                id: "lib", name: "Lib", summary: "A library.", symbol: "folder", order: 2, assetsFolder: "assets", assetRoot: "lib", rootKind: "user",
                sourcePath: "library.json", sourceText: Data("library-bytes".utf8), sourceDigest: "d1"
            ))
            for (index, category) in ["a", "b"].enumerated() {
                context.insert(LumenSchemaV3.CategoryRecord(
                    key: "lib/\(category)", libraryID: "lib", categoryID: category, name: category.uppercased(), summary: "", symbol: "", media: "image", order: index,
                    sourcePath: "categories/\(category)/category.json", sourceText: nil, sourceDigest: nil
                ))
            }
            let now = Date()
            for (index, document) in documents.enumerated() {
                let key = "lib/\(document.id)"
                let data = try SceneCanonical.data(document)
                context.insert(LumenSchemaV3.SceneRecord(
                    key: key, libraryID: "lib", categoryID: categories[document.id] ?? "a", sceneID: document.id, order: index % 2,
                    name: document.meta?.name ?? document.id, summary: "A scene.", kind: "still", tags: ["test"], width: 1920, height: 1080,
                    fps: 30, duration: 0, originGenerator: index == 0 ? "examples" : nil, digest: SceneDigest.of(document).value, revision: index == 0 ? 2 : 1,
                    sourcePath: "categories/\(categories[document.id] ?? "a")/scenes/\(document.id).lumen.json", sourceDigest: "sd\(index)", sourceKept: true,
                    componentTypes: ["Group"], nodeCount: 1, createdAt: now, updatedAt: now
                ))
                context.insert(LumenSchemaV3.SceneBlobRecord(key: key, document: data, sourceText: data))
                context.insert(LumenSchemaV3.RevisionRecord(
                    sceneKey: key, revision: 1, digest: SceneDigest.of(document).value, label: "Import", author: "importer", date: now, opCount: 0,
                    forward: Data("[]".utf8), inverse: Data("[]".utf8), hasSnapshot: true
                ))
                context.insert(LumenSchemaV3.RevisionBlobRecord(sceneKey: key, revision: 1, snapshot: data))
            }
            // The one extra revision: revision 2 of `s1`.
            context.insert(LumenSchemaV3.RevisionRecord(
                sceneKey: "lib/s1", revision: 2, digest: SceneDigest.of(documents[0]).value, label: "Retitle", author: "agent", date: now, opCount: 1,
                forward: Data("[]".utf8), inverse: Data("[]".utf8), hasSnapshot: false
            ))
            context.insert(LumenSchemaV3.SettingRecord(key: "k", value: "v"))
            try context.save()
        }

        let db = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        for document in documents { #expect(try await db.scene(SceneRef(library: "lib", scene: document.id)).document == document) }
        let libraries = try await db.libraries()
        #expect(libraries.map(\.id) == ["lib"] && libraries.first?.sceneCount == 3 && libraries.first?.folderID == nil)
        #expect(libraries.first?.name == "Lib" && libraries.first?.order == 2)
        #expect(try await db.folders().isEmpty)
        #expect(try await db.categories(in: "lib").map(\.sceneCount) == [2, 1])
        #expect(try await db.revisions(of: SceneRef(library: "lib", scene: "s1"), limit: 10).map(\.revision) == [2, 1])
        #expect(try await db.revisions(of: SceneRef(library: "lib", scene: "s2"), limit: 10).map(\.revision) == [1])
        #expect(try await db.summary(SceneRef(library: "lib", scene: "s1")).origin == .generated(by: "examples"))
        #expect(try await db.setting("k") == "v")

        // The new schema takes writes: a folder, a library in it, and a page moved into that library with its history.
        try await db.upsertFolder(FolderManifest(id: "team", name: "Team"))
        try await db.createLibrary(LibraryManifest(id: "other", name: "Other", categories: []), folder: "team", rootKind: "user", assetRoot: "other")
        let moves = try await db.movePage("lib/a", toLibrary: "other", index: nil)
        #expect(moves.map(\.to.description) == ["other/s1", "other/s2"])
        #expect(try await db.revisions(of: SceneRef(library: "other", scene: "s1"), limit: 10).map(\.revision) == [2, 1])
        #expect(try await db.libraries().map(\.folderID) == [nil, "team"])
        await db.close()

        // A second open reads the migrated and changed file again.
        let again = try SceneDatabase.open(location, role: .reader, catalog: reviseCatalog)
        #expect(try await again.folders().map(\.id) == ["team"])
        #expect(try await again.scene(SceneRef(library: "other", scene: "s2")).document == documents[1])
        await again.close()
    }
}
