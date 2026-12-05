import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// Folders of design files and the libraries in them (I-APP-DB-4): `folders()`, `upsertFolder`, `deleteFolder`, `createLibrary`,
// `setFolder`, `deleteLibrary`, and the files `folder.json` (import, export). Real SwiftData engine, real files, temporary folders.
// Each write is one transaction: a thrown error changes nothing.

/// Every folder, library, page and scene of the store as lines of text, to see that a failed write changed nothing.
func storeShape(_ db: SceneDatabase) async throws -> [String] {
    var lines: [String] = []
    for library in try await db.libraries() {
        lines.append("L \(library.id) folder=\(library.folderID ?? "-") scenes=\(library.sceneCount) order=\(library.order)")
        for category in try await db.categories(in: library.id) {
            lines.append("C \(category.id) order=\(category.order) scenes=\(category.sceneCount)")
            for scene in try await db.scenes(matching: SceneQuery(library: library.id, category: category.categoryID, limit: 500)).scenes {
                lines.append("S \(scene.ref) order=\(scene.order) \(scene.digest) r\(scene.revision)")
            }
        }
    }
    for folder in try await db.folders() { lines.append("F \(folder.id) \(folder.name) libraries=\(folder.libraryCount) order=\(folder.order)") }
    return lines
}

/// Writes `folder.json` into `directory` (created) with hand-made bytes, and returns them.
@discardableResult
func writeFolderJSON(_ id: String, name: String = "Team", extra: String = "", in directory: URL) throws -> Data {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let data = Data("{\n  \"schemaVersion\" : 1,\n  \"id\" : \"\(id)\",\n  \"name\" : \"\(name)\"\(extra)\n}".utf8)
    try data.write(to: directory.appendingPathComponent("folder.json"))
    return data
}

@Suite struct FolderStoreTests {
    private func memory() throws -> SceneDatabase { try SceneDatabase.inMemory(catalog: reviseCatalog) }

    @Test func foldersAreListedByOrderThenIdWithTheirLibraryCount() async throws {
        let db = try memory()
        try await db.upsertFolder(FolderManifest(id: "zeta", name: "Z", order: 1))
        try await db.upsertFolder(FolderManifest(id: "beta", name: "B"))
        try await db.upsertFolder(FolderManifest(id: "alpha", name: "A"))
        try await db.upsertFolder(FolderManifest(id: "first", name: "F", summary: "S", symbol: "folder", order: 0))
        try await db.createLibrary(LibraryManifest(id: "lib-a", name: "A", categories: []), folder: "zeta", rootKind: "user", assetRoot: "a")
        try await db.createLibrary(LibraryManifest(id: "lib-b", name: "B", categories: []), folder: "zeta", rootKind: "user", assetRoot: "b")
        try await db.createLibrary(LibraryManifest(id: "lib-c", name: "C", categories: []), folder: nil, rootKind: "user", assetRoot: "c")
        let folders = try await db.folders()
        #expect(folders.map(\.id) == ["first", "zeta", "alpha", "beta"])
        #expect(folders.map(\.libraryCount) == [0, 2, 0, 0])
        #expect(folders.first == FolderSummary(id: "first", name: "F", summary: "S", symbol: "folder", order: 0, libraryCount: 0))
    }

    @Test func upsertFolderCreatesChangesAndLeavesAnEqualFolderAlone() async throws {
        let db = try memory()
        try await db.upsertFolder(FolderManifest(id: "team", name: "Team"))
        try await db.upsertFolder(FolderManifest(id: "team", name: "Crew", summary: "Us"))
        #expect(try await db.folders().map(\.name) == ["Crew"])
        let before = try await storeShape(db)
        try await db.upsertFolder(FolderManifest(id: "team", name: "Crew", summary: "Us"))
        #expect(try await storeShape(db) == before)
        await #expect(throws: StoreError.invalidID("Bad Id")) { try await db.upsertFolder(FolderManifest(id: "Bad Id", name: "x")) }
        #expect(try await db.folders().count == 1)
    }

    @Test func deleteFolderNeedsAFolderWithNoLibrary() async throws {
        let db = try memory()
        try await db.upsertFolder(FolderManifest(id: "team", name: "Team"))
        try await db.createLibrary(LibraryManifest(id: "lib-a", name: "A", categories: []), folder: "team", rootKind: "user", assetRoot: "a")
        let before = try await storeShape(db)
        await #expect(throws: StoreError.folderInUse(folder: "team", libraries: ["lib-a"])) { try await db.deleteFolder("team") }
        await #expect(throws: StoreError.unknownFolder("nope")) { try await db.deleteFolder("nope") }
        #expect(try await storeShape(db) == before)
        #expect(await db.hasUnsavedChanges() == false)
        try await db.setFolder(ofLibrary: "lib-a", to: nil)
        try await db.deleteFolder("team")
        #expect(try await db.folders().isEmpty)
        // The library is still there.
        #expect(try await db.libraries().map(\.id) == ["lib-a"])
    }

    @Test func createLibraryMakesAnEmptyLibraryInAFolder() async throws {
        let db = try memory()
        try await db.upsertFolder(FolderManifest(id: "team", name: "Team"))
        let summary = try await db.createLibrary(
            LibraryManifest(id: "lib-a", name: "A", summary: "Sum", symbol: "star", categories: ["categories/ignored/category.json"], assets: "assets", order: 3),
            folder: "team", rootKind: "external", assetRoot: "/tmp/somewhere"
        )
        #expect(summary == LibrarySummary(id: "lib-a", name: "A", summary: "Sum", symbol: "star", order: 3, sceneCount: 0, folderID: "team"))
        #expect(try await db.libraries() == [summary])
        // The categories of the manifest are ignored: a new library has none.
        #expect(try await db.categories(in: "lib-a").isEmpty)
    }

    @Test func createLibraryFailsWithNothingChangedForAnExistingIdAnUnknownFolderABadIdAndABadRootKind() async throws {
        let db = try memory()
        try await db.upsertFolder(FolderManifest(id: "team", name: "Team"))
        try await db.createLibrary(LibraryManifest(id: "lib-a", name: "A", categories: []), folder: nil, rootKind: "user", assetRoot: "a")
        let before = try await storeShape(db)
        await #expect(throws: StoreError.libraryExists("lib-a")) {
            try await db.createLibrary(LibraryManifest(id: "lib-a", name: "Again", categories: []), folder: "team", rootKind: "user", assetRoot: "a")
        }
        await #expect(throws: StoreError.unknownFolder("nope")) {
            try await db.createLibrary(LibraryManifest(id: "lib-b", name: "B", categories: []), folder: "nope", rootKind: "user", assetRoot: "b")
        }
        await #expect(throws: StoreError.invalidID("Lib B")) {
            try await db.createLibrary(LibraryManifest(id: "Lib B", name: "B", categories: []), folder: nil, rootKind: "user", assetRoot: "b")
        }
        await #expect(throws: StoreError.self) {
            try await db.createLibrary(LibraryManifest(id: "lib-b", name: "B", categories: []), folder: nil, rootKind: "cloud", assetRoot: "b")
        }
        #expect(try await storeShape(db) == before)
        #expect(await db.hasUnsavedChanges() == false)
    }

    @Test func createLibraryAtADirectoryTakesItsPlaceFromTheDirectoryAsAnImportDoes() async throws {
        // The seed folder holds the directory, so the library is a `seed` library with a relative path, and its asset folder resolves.
        let seed = reviseFolder("seed")
        let location = StoreLocation(directory: reviseFolder("store"), seedLibrariesDirectory: seed)
        defer {
            try? FileManager.default.removeItem(at: seed)
            try? FileManager.default.removeItem(at: location.directory)
        }
        let db = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        let directory = seed.appendingPathComponent("team/lib-a", isDirectory: true)
        let source = try writeReviseLibrary("src", categories: [FolderCategory("p", scenes: ["s1"])], assets: "assets")
        defer { try? FileManager.default.removeItem(at: source) }
        _ = try await db.importLibrary(from: source, author: .importer, generatedScenes: [:])
        try await db.upsertFolder(FolderManifest(id: "team", name: "Team"))
        try await db.createLibrary(LibraryManifest(id: "lib-a", name: "A", categories: [], assets: "assets"), folder: "team", at: directory)
        _ = try await db.exportLibrary("lib-a", to: directory)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("library.json").path))
        let ref = SceneRef(library: "src", scene: "s1")
        #expect(try await db.scene(ref).assetDirectory == nil)
        try await db.movePage("src/p", toLibrary: "lib-a", index: nil)
        let moved = SceneRef(library: "lib-a", scene: "s1")
        // The asset folder of a moved page is the one of the TARGET library; the store moves no file.
        #expect(try await db.scene(moved).assetDirectory == nil)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("assets/s1/Shapes"), withIntermediateDirectories: true)
        #expect(try await db.scene(moved).assetDirectory?.standardizedFileURL.path == directory.appendingPathComponent("assets/s1").standardizedFileURL.path)
        await db.close()
    }

    @Test func anImportFromANewPlaceInTheSeedFolderMovesTheAssetRootAndACopyOutsideDoesNot() async throws {
        // A library that moved inside the seed folder (into a folder of design files) is imported from its new place:
        // its scenes then find their assets there. An import of a copy outside the seed folder changes nothing.
        let seed = reviseFolder("seed-move")
        let location = StoreLocation(directory: reviseFolder("store-move"), seedLibrariesDirectory: seed)
        let outside = reviseFolder("outside-copy")
        defer { for url in [seed, location.directory, outside] { try? FileManager.default.removeItem(at: url) } }
        let db = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        let categories = [FolderCategory("p", scenes: ["s1"])]
        let old = seed.appendingPathComponent("lib-a", isDirectory: true)
        let new = seed.appendingPathComponent("team/lib-a", isDirectory: true)
        _ = try writeReviseLibrary("lib-a", categories: categories, assets: "assets", at: old)
        _ = try await db.importLibrary(from: old, author: .importer, generatedScenes: [:])
        try FileManager.default.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: old, to: new)
        try FileManager.default.createDirectory(at: new.appendingPathComponent("assets/s1/Photos"), withIntermediateDirectories: true)
        let ref = SceneRef(library: "lib-a", scene: "s1")
        #expect(try await db.scene(ref).assetDirectory == nil)
        let report = try await db.importLibrary(from: new, author: .importer, generatedScenes: [:])
        #expect(report.conflicts.isEmpty && report.created == 0)
        let moved = new.appendingPathComponent("assets/s1").standardizedFileURL.path
        #expect(try await db.scene(ref).assetDirectory?.standardizedFileURL.path == moved)
        _ = try writeReviseLibrary("lib-a", categories: categories, assets: "assets", at: outside)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("assets/s1/Photos"), withIntermediateDirectories: true)
        _ = try await db.importLibrary(from: outside, author: .importer, generatedScenes: [:])
        #expect(try await db.scene(ref).assetDirectory?.standardizedFileURL.path == moved)
        await db.close()
    }

    @Test func createLibraryAtAnOutsideDirectoryIsExternal() async throws {
        let outside = reviseFolder("outside")
        defer { try? FileManager.default.removeItem(at: outside) }
        let db = try memory()
        try await db.createLibrary(LibraryManifest(id: "lib-a", name: "A", categories: [], assets: "assets"), folder: nil, at: outside)
        let source = try writeReviseLibrary("src", categories: [FolderCategory("p", scenes: ["s1"])], assets: "assets")
        defer { try? FileManager.default.removeItem(at: source) }
        _ = try await db.importLibrary(from: source, author: .importer, generatedScenes: [:])
        _ = try await db.exportLibrary("lib-a", to: outside)
        try await db.movePage("src/p", toLibrary: "lib-a", index: nil)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("assets/s1/Photos"), withIntermediateDirectories: true)
        #expect(try await db.scene(SceneRef(library: "lib-a", scene: "s1")).assetDirectory?.standardizedFileURL.path == outside.appendingPathComponent("assets/s1").standardizedFileURL.path)
    }

    @Test func setFolderPutsALibraryInAFolderAndOutAndDoesNotChangeLibraryJSON() async throws {
        let folder = try writeReviseLibrary("lib", categories: [FolderCategory("a", scenes: ["s1"])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try memory()
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        try await db.upsertFolder(FolderManifest(id: "team", name: "Team"))
        try await db.setFolder(ofLibrary: "lib", to: "team")
        #expect(try await db.libraries().map(\.folderID) == ["team"])
        // The folder is the parent directory on disk, not a field of `library.json`: the export writes no file.
        #expect(try await db.exportLibrary("lib", to: folder).isEmpty)
        let before = try await storeShape(db)
        await #expect(throws: StoreError.unknownFolder("nope")) { try await db.setFolder(ofLibrary: "lib", to: "nope") }
        await #expect(throws: StoreError.unknownLibrary("nope")) { try await db.setFolder(ofLibrary: "nope", to: "team") }
        #expect(try await storeShape(db) == before)
        try await db.setFolder(ofLibrary: "lib", to: nil)
        #expect(try await db.libraries().map(\.folderID) == [nil])
    }

    @Test func deleteLibraryNeedsALibraryWithNoCategory() async throws {
        let folder = try writeReviseLibrary("lib", categories: [FolderCategory("a", scenes: ["s1"])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try memory()
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        let before = try await storeShape(db)
        await #expect(throws: StoreError.libraryNotEmpty(library: "lib", categories: 1)) { try await db.deleteLibrary("lib") }
        await #expect(throws: StoreError.unknownLibrary("nope")) { try await db.deleteLibrary("nope") }
        #expect(try await storeShape(db) == before)
        #expect(await db.hasUnsavedChanges() == false)
        try await db.deletePage("lib/a")
        try await db.deleteLibrary("lib")
        #expect(try await db.libraries().isEmpty)
    }

    @Test func aReaderCannotWriteFoldersOrLibraries() async throws {
        let location = StoreLocation(directory: reviseFolder("reader"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let writer = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        try await writer.upsertFolder(FolderManifest(id: "team", name: "Team"))
        await writer.close()
        let reader = try SceneDatabase.open(location, role: .reader, catalog: reviseCatalog)
        #expect(try await reader.folders().map(\.id) == ["team"])
        await #expect(throws: StoreError.readOnly) { try await reader.upsertFolder(FolderManifest(id: "x", name: "x")) }
        await #expect(throws: StoreError.readOnly) { try await reader.deleteFolder("team") }
        await #expect(throws: StoreError.readOnly) { try await reader.createLibrary(LibraryManifest(id: "l", name: "L", categories: []), folder: nil, rootKind: "user", assetRoot: "l") }
        await #expect(throws: StoreError.readOnly) { try await reader.setFolder(ofLibrary: "l", to: nil) }
        await #expect(throws: StoreError.readOnly) { try await reader.deleteLibrary("l") }
        await #expect(throws: StoreError.readOnly) { try await reader.movePage("l/c", toLibrary: "m", index: nil) }
        await #expect(throws: StoreError.readOnly) { try await reader.deletePage("l/c") }
        await #expect(throws: StoreError.readOnly) { _ = try await reader.importFolder(from: location.directory) }
        await reader.close()
    }
}

@Suite struct FolderFilesTests {
    @Test func importOfALibraryInAFolderDirectoryReadsTheFolderAndPutsTheLibraryInIt() async throws {
        let root = reviseFolder("tree")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = root.appendingPathComponent("team", isDirectory: true)
        try writeFolderJSON("team", extra: ",\n  \"order\" : 2", in: team)
        _ = try writeReviseLibrary("lib-a", categories: [FolderCategory("a", scenes: ["s1"])], at: team.appendingPathComponent("lib-a"))
        _ = try writeReviseLibrary("lib-b", categories: [FolderCategory("b", scenes: ["t1"])], at: team.appendingPathComponent("lib-b"))
        _ = try writeReviseLibrary("loose", categories: [FolderCategory("c", scenes: ["u1"])], at: root.appendingPathComponent("loose"))
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        for name in ["team/lib-a", "team/lib-b", "loose"] {
            let report = try await db.importLibrary(from: root.appendingPathComponent(name), author: .importer, generatedScenes: [:])
            #expect(report.created == 1 && report.issues.isEmpty && report.conflicts.isEmpty, "\(name)")
        }
        #expect(try await db.folders() == [FolderSummary(id: "team", name: "Team", summary: "", symbol: "", order: 2, libraryCount: 2)])
        let folderOfLibrary = Dictionary(uniqueKeysWithValues: try await db.libraries().map { ($0.id, $0.folderID) })
        #expect(folderOfLibrary == ["lib-a": "team", "lib-b": "team", "loose": nil] as [String: String?])
    }

    @Test func importOfALibraryUnderAParentWithNoFolderJsonLeavesTheFolderAlone() async throws {
        let folder = try writeReviseLibrary("lib", categories: [FolderCategory("a", scenes: ["s1"])])
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(try await db.libraries().map(\.folderID) == [nil])
        try await db.upsertFolder(FolderManifest(id: "team", name: "Team"))
        try await db.setFolder(ofLibrary: "lib", to: "team")
        // The old layout again: the store keeps the folder that the operator gave the library.
        let report = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(report.issues.isEmpty && report.conflicts.isEmpty)
        #expect(try await db.libraries().map(\.folderID) == ["team"])
    }

    @Test func aLibraryThatTheStorePutInAnotherFolderKeepsItAndTheImportSaysSo() async throws {
        let root = reviseFolder("keep")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = root.appendingPathComponent("team", isDirectory: true)
        try writeFolderJSON("team", in: team)
        _ = try writeReviseLibrary("lib", categories: [FolderCategory("a", scenes: ["s1"])], at: team.appendingPathComponent("lib"))
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: team.appendingPathComponent("lib"), author: .importer, generatedScenes: [:])
        try await db.upsertFolder(FolderManifest(id: "other", name: "Other"))
        try await db.setFolder(ofLibrary: "lib", to: "other")
        let report = try await db.importLibrary(from: team.appendingPathComponent("lib"), author: .importer, generatedScenes: [:])
        #expect(try await db.libraries().map(\.folderID) == ["other"])
        #expect(report.issues.contains { $0.contains("lib") && $0.contains("other") && $0.contains("team") })
    }

    @Test func aFolderJsonThatBothSidesChangedIsAConflictAndTheStoreKeepsItsVersion() async throws {
        let root = reviseFolder("conflict")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = root.appendingPathComponent("team", isDirectory: true)
        try writeFolderJSON("team", name: "Team", in: team)
        _ = try writeReviseLibrary("lib", categories: [FolderCategory("a", scenes: ["s1"])], at: team.appendingPathComponent("lib"))
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: team.appendingPathComponent("lib"), author: .importer, generatedScenes: [:])
        // The store changes the folder, then the file changes too.
        try await db.upsertFolder(FolderManifest(id: "team", name: "Store name"))
        try writeFolderJSON("team", name: "File name", in: team)
        let report = try await db.importLibrary(from: team.appendingPathComponent("lib"), author: .importer, generatedScenes: [:])
        #expect(report.conflicts == ["../folder.json"])
        #expect(try await db.folders().map(\.name) == ["Store name"])
        #expect(try await db.importFolder(from: team) == ["folder.json"])
        // A file that changed while the store did not change the folder updates it.
        let other = try SceneDatabase.inMemory(catalog: reviseCatalog)
        #expect(try await other.importFolder(from: team) == [])
        try writeFolderJSON("team", name: "Newer", in: team)
        #expect(try await other.importFolder(from: team) == [])
        #expect(try await other.folders().map(\.name) == ["Newer"])
    }

    @Test func aFolderJsonThatIsNotValidFailsTheImportBeforeAnythingChanges() async throws {
        let root = reviseFolder("bad")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = root.appendingPathComponent("team", isDirectory: true)
        try FileManager.default.createDirectory(at: team, withIntermediateDirectories: true)
        try Data("{ \"schemaVersion\": 9, \"id\": \"team\", \"name\": \"T\" }".utf8).write(to: team.appendingPathComponent("folder.json"))
        _ = try writeReviseLibrary("lib", categories: [FolderCategory("a", scenes: ["s1"])], at: team.appendingPathComponent("lib"))
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        await #expect(throws: StoreError.self) { _ = try await db.importLibrary(from: team.appendingPathComponent("lib"), author: .importer, generatedScenes: [:]) }
        await #expect(throws: StoreError.self) { _ = try await db.importFolder(from: team) }
        #expect(try await db.libraries().isEmpty)
        #expect(try await db.folders().isEmpty)
    }

    @Test func importThenExportFolderAndLibraryWritesBytesIdenticalToTheFiles_I_APP_DB_3() async throws {
        let root = reviseFolder("roundtrip")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = root.appendingPathComponent("team", isDirectory: true)
        let folderBytes = try writeFolderJSON("team", extra: ",\n  \"summary\" : \"Hand made\",\n  \"symbol\" : \"person.3\",\n  \"order\" : 1", in: team)
        let libraryDirectory = team.appendingPathComponent("lib")
        _ = try writeReviseLibrary("lib", categories: [FolderCategory("a", scenes: ["s1", "s2"])], at: libraryDirectory)
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        _ = try await db.importLibrary(from: libraryDirectory, author: .importer, generatedScenes: [:])
        let out = reviseFolder("roundtrip-out")
        defer { try? FileManager.default.removeItem(at: out) }
        #expect(try await db.exportFolder("team", to: out) == ["folder.json"])
        #expect(try await db.exportLibrary("lib", to: out.appendingPathComponent("lib")).count == 4)
        #expect(try Data(contentsOf: out.appendingPathComponent("folder.json")) == folderBytes)
        for path in ShippedData.files(in: libraryDirectory, suffix: ".json") {
            #expect(try Data(contentsOf: out.appendingPathComponent("lib").appendingPathComponent(path)) == Data(contentsOf: libraryDirectory.appendingPathComponent(path)), "\(path)")
        }
        // Into the folder that holds the files already, nothing is written.
        #expect(try await db.exportFolder("team", to: team).isEmpty)
        #expect(try await db.exportLibrary("lib", to: libraryDirectory).isEmpty)
        // The rule holds for the whole tree: the same files, no other.
        #expect(ShippedData.files(in: out, suffix: ".json") == ShippedData.files(in: team, suffix: ".json"))
    }

    @Test func aChangedFolderIsExportedInTheCanonicalFormOnceAndThenKeptByteForByte() async throws {
        let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
        try await db.upsertFolder(FolderManifest(id: "team", name: "Team", summary: "Us", order: 5))
        let out = reviseFolder("canonical")
        defer { try? FileManager.default.removeItem(at: out) }
        #expect(try await db.exportFolder("team", to: out) == ["folder.json"])
        let written = try Data(contentsOf: out.appendingPathComponent("folder.json"))
        #expect(try JSONDecoder().decode(FolderManifest.self, from: written) == FolderManifest(id: "team", name: "Team", summary: "Us", order: 5))
        #expect(try await db.exportFolder("team", to: out).isEmpty)
        // A second store reads the file back and exports the same bytes.
        let again = try SceneDatabase.inMemory(catalog: reviseCatalog)
        #expect(try await again.importFolder(from: out).isEmpty)
        let copy = reviseFolder("canonical-copy")
        defer { try? FileManager.default.removeItem(at: copy) }
        _ = try await again.exportFolder("team", to: copy)
        #expect(try Data(contentsOf: copy.appendingPathComponent("folder.json")) == written)
        await #expect(throws: StoreError.unknownFolder("nope")) { _ = try await db.exportFolder("nope", to: out) }
    }

    @Test func aReaderExportsAFolderFileAndChangesNoRow() async throws {
        let location = StoreLocation(directory: reviseFolder("reader-export"))
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let writer = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        try await writer.upsertFolder(FolderManifest(id: "team", name: "Team"))
        let reader = try SceneDatabase.open(location, role: .reader, catalog: reviseCatalog)
        let out = reviseFolder("reader-out")
        defer { try? FileManager.default.removeItem(at: out) }
        #expect(try await reader.exportFolder("team", to: out) == ["folder.json"])
        // The reader set no source field, so the writer still has no source and writes the same canonical bytes.
        let again = reviseFolder("writer-out")
        defer { try? FileManager.default.removeItem(at: again) }
        #expect(try await writer.exportFolder("team", to: again) == ["folder.json"])
        #expect(try Data(contentsOf: again.appendingPathComponent("folder.json")) == Data(contentsOf: out.appendingPathComponent("folder.json")))
    }
}
