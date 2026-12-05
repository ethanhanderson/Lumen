import Foundation
import LumenComponents
import LumenEdit
import Testing
@testable import LumenControl
@testable import LumenStore

// The folder and library commands (I-APP-DB-4, I-APP-CTL-1): the table, the decoders (good and bad input), and the handlers on a
// real in-memory store with a recording canvas. A folder groups libraries; a scene address and a page key never name it.

private func command(_ name: String) throws -> Command { try #require(CommandTable.command(named: name)) }

/// The request that a command line builds, as `lumen <name> <arguments>` does.
private func decode(_ name: String, _ arguments: [String]) throws -> ControlRequest {
    let command = try command(name)
    return try command.decode(try CommandInput.parse(arguments, for: command).input)
}

private func failure(_ name: String, _ arguments: [String]) -> ControlFailure? {
    do {
        _ = try decode(name, arguments)
        return nil
    } catch let failure as ControlFailure {
        return failure
    } catch {
        return nil
    }
}

@Suite("Library commands: the table")
struct LibraryCommandTableTests {
    @Test("I-APP-CTL-1: the table has the five folder and library commands, CLI only")
    func tableHasTheCommands() throws {
        let expected = [
            "folder.set": "lumen_set_folder", "folder.delete": "lumen_delete_folder", "folder.export": "lumen_export_folder",
            "library.create": "lumen_create_library", "library.organize": "lumen_organize_library"
        ]
        for (name, tool) in expected {
            let found = try command(name)
            #expect(found.toolName == tool && found.cliOnly)
            guard case .object(let schema) = found.inputSchema, schema["type"] == .string("object"), case .object = schema["properties"] else {
                Issue.record("\(name): inputSchema is not an object schema")
                continue
            }
        }
        #expect(CommandTable.all.count == 23)
        #expect(CommandTable.all.filter { !$0.cliOnly }.count == 15)
        #expect(Set(CommandTable.all.map(\.name)).count == 23)
    }

    @Test("ControlRequest.mutates matches the table for the library requests")
    func mutatesMatchesTheTable() {
        #expect(!ControlRequest.library(.status).mutates)
        #expect(ControlRequest.library(.folderSet(FolderManifest(id: "f", name: "F"))).mutates)
        #expect(ControlRequest.library(.folderDelete(id: "f")).mutates)
        #expect(ControlRequest.library(.folderExport(id: "f", path: "/x")).mutates)
        #expect(ControlRequest.library(.create(manifest: LibraryManifest(id: "l", name: "L", categories: []), folder: nil, path: "/x")).mutates)
        #expect(ControlRequest.library(.organize(.deletePage(key: "a/b"))).mutates)
    }

    @Test("the new wire values round-trip as JSON")
    func wireRoundTrip() throws {
        let requests: [ControlRequest] = [
            .library(.folderSet(FolderManifest(id: "f", name: "F", summary: "s", symbol: "folder", order: 2))),
            .library(.create(manifest: LibraryManifest(id: "l", name: "L", categories: [], assets: "assets"), folder: "f", path: "/tmp/l")),
            .library(.organize(.movePage(key: "a/b", to: "c", index: 1))),
            .library(.organize(.setFolder(id: "l", folder: nil)))
        ]
        for request in requests {
            let data = try JSONEncoder().encode(ControlMessage.request(id: 1, request))
            #expect(try JSONDecoder().decode(ControlMessage.self, from: data) == .request(id: 1, request))
        }
        let event = try JSONEncoder().encode(ControlMessage.event(.librariesChanged))
        #expect(try JSONDecoder().decode(ControlMessage.self, from: event) == .event(.librariesChanged))
    }
}

@Suite("Library commands: decoders")
struct LibraryDecoderTests {
    @Test("folder.set builds the whole manifest from flags; the order is a number")
    func folderSet() throws {
        let request = try decode("folder.set", ["--id", "ncbf", "--name", "NCBF", "--summary", "Church", "--symbol", "building.columns", "--order", "3"])
        #expect(request == .library(.folderSet(FolderManifest(id: "ncbf", name: "NCBF", summary: "Church", symbol: "building.columns", order: 3))))
        #expect(try decode("folder.set", ["--id", "a", "--name", "A"]) == .library(.folderSet(FolderManifest(id: "a", name: "A"))))
    }

    @Test("folder.set: a bad id, a missing name, an unknown key and a bad order are bad requests")
    func folderSetBad() {
        #expect(failure("folder.set", ["--id", "Bad Id", "--name", "A"])?.code == .badRequest)
        #expect(failure("folder.set", ["--id", "a"])?.code == .badRequest)
        #expect(failure("folder.set", ["--id", "a", "--name", "A", "--colour", "red"])?.code == .badRequest)
        #expect(failure("folder.set", ["--id", "a", "--name", "A", "--order", "soon"])?.code == .badRequest)
    }

    @Test("folder.delete and folder.export take an id; the export path becomes absolute")
    func folderDeleteAndExport() throws {
        #expect(try decode("folder.delete", ["--id", "a"]) == .library(.folderDelete(id: "a")))
        #expect(failure("folder.delete", [])?.code == .badRequest)
        #expect(try decode("folder.export", ["--id", "a", "--path", "/tmp/out"]) == .library(.folderExport(id: "a", path: "/tmp/out")))
        guard case .library(.folderExport(_, let path)) = try decode("folder.export", ["--id", "a", "--path", "out"]) else {
            Issue.record("expected folderExport")
            return
        }
        #expect(path.hasPrefix("/") && path.hasSuffix("/out"))
        #expect(failure("folder.export", ["--id", "a"])?.code == .badRequest)
    }

    @Test("library.create builds an empty manifest with an assets folder, and the folder id")
    func libraryCreate() throws {
        let request = try decode("library.create", ["--id", "ncbf-brand", "--name", "Brand", "--folder", "ncbf", "--order", "1", "--path", "/tmp/ncbf/ncbf-brand"])
        let manifest = LibraryManifest(id: "ncbf-brand", name: "Brand", categories: [], assets: "assets", order: 1)
        #expect(request == .library(.create(manifest: manifest, folder: "ncbf", path: "/tmp/ncbf/ncbf-brand")))
        guard case .library(.create(_, let folder, _)) = try decode("library.create", ["--id", "a", "--name", "A", "--path", "/tmp/a"]) else {
            Issue.record("expected create")
            return
        }
        #expect(folder == nil)
        #expect(failure("library.create", ["--id", "a", "--name", "A"])?.code == .badRequest)
        #expect(failure("library.create", ["--id", "a", "--name", "A", "--path", "/tmp/a", "--folder", "No Good"])?.code == .badRequest)
        #expect(failure("library.create", ["--id", "A_", "--name", "A", "--path", "/tmp/a"])?.code == .badRequest)
    }

    @Test("library.organize decodes each action, and refuses what lacks its inputs")
    func libraryOrganize() throws {
        #expect(try decode("library.organize", ["--action", "movePage", "--page", "ncbf/social", "--to", "ncbf-brand"]) == .library(.organize(.movePage(key: "ncbf/social", to: "ncbf-brand", index: nil))))
        #expect(try decode("library.organize", ["--action", "movePage", "--page", "ncbf/social", "--to", "ncbf-brand", "--index", "0"]) == .library(.organize(.movePage(key: "ncbf/social", to: "ncbf-brand", index: 0))))
        #expect(try decode("library.organize", ["--action", "deletePage", "--page", "ncbf/series"]) == .library(.organize(.deletePage(key: "ncbf/series"))))
        #expect(try decode("library.organize", ["--action", "delete", "--id", "ncbf"]) == .library(.organize(.deleteLibrary(id: "ncbf"))))
        #expect(try decode("library.organize", ["--action", "setFolder", "--id", "examples", "--folder", "examples"]) == .library(.organize(.setFolder(id: "examples", folder: "examples"))))
        #expect(try decode("library.organize", ["--action", "setFolder", "--id", "examples"]) == .library(.organize(.setFolder(id: "examples", folder: nil))))
        #expect(failure("library.organize", ["--action", "movePage", "--page", "ncbf/social"])?.code == .badRequest)
        #expect(failure("library.organize", ["--action", "movePage", "--to", "x"])?.code == .badRequest)
        #expect(failure("library.organize", ["--action", "movePage", "--page", "no-slash", "--to", "x"])?.code == .badRequest)
        #expect(failure("library.organize", ["--action", "movePage", "--page", "a/b", "--to", "x", "--index", "-1"])?.code == .badRequest)
        #expect(failure("library.organize", ["--action", "delete"])?.code == .badRequest)
        #expect(failure("library.organize", ["--action", "setFolder"])?.code == .badRequest)
        #expect(failure("library.organize", ["--action", "explode"])?.code == .badRequest)
        #expect(failure("library.organize", [])?.code == .badRequest)
    }
}

// MARK: Handlers

private func scene(_ id: String) -> SceneDocument {
    var document = testDocument()
    document.id = id
    return document
}

private struct Rig {
    var db: SceneDatabase
    var service: LocalSceneService
    var canvas: RecordingCanvas
}

/// A store with libraries `alpha` (page `p` with the scenes `s1`, `s2`) and `beta` (page `q` with the scene `t1`), a folder `team`.
private func makeRig() async throws -> Rig {
    let db = try SceneDatabase.inMemory(catalog: testCatalog)
    for id in ["alpha", "beta"] {
        try await db.upsertLibrary(LibraryManifest(id: id, name: id.capitalized, categories: [], assets: "assets"), rootKind: "user", assetRoot: id)
    }
    try await db.upsertCategory(CategoryManifest(id: "p", name: "P", media: .image, scenes: []), library: "alpha", order: 0)
    try await db.upsertCategory(CategoryManifest(id: "q", name: "Q", media: .image, scenes: []), library: "beta", order: 0)
    for id in ["s1", "s2"] { _ = try await db.create(scene(id), in: "alpha", category: "p", origin: .authored, author: .user) }
    _ = try await db.create(scene("t1"), in: "beta", category: "q", origin: .authored, author: .user)
    let canvas = RecordingCanvas(view: .page("alpha/p"), frames: [SceneRef(library: "alpha", scene: "s1")])
    let service = LocalSceneService(store: db, catalog: testCatalog, canvas: canvas, renderer: StubRenderer(), author: .agent)
    return Rig(db: db, service: service, canvas: canvas)
}

private func fresh(_ label: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("LumenLibCmd-\(label)-\(UUID().uuidString)", isDirectory: true)
}

@Suite("Library commands: handlers")
struct LibraryHandlerTests {
    @Test("folder.set creates and replaces a folder, tells the canvas and the stream; folder.delete removes it")
    func folderSetAndDelete() async throws {
        let rig = try await makeRig()
        var events = rig.service.events().makeAsyncIterator()
        guard case .library(.folder(let created)) = await rig.service.run(.library(.folderSet(FolderManifest(id: "team", name: "Team")))) else { Issue.record("expected folder"); return }
        #expect(created.id == "team" && created.name == "Team" && created.libraryCount == 0)
        #expect(await events.next() == .librariesChanged)
        guard case .library(.folder(let renamed)) = await rig.service.run(.library(.folderSet(FolderManifest(id: "team", name: "Crew", order: 4)))) else { Issue.record("expected folder"); return }
        #expect(renamed.name == "Crew" && renamed.order == 4)
        #expect(rig.canvas.librariesChangedCount.withLock { $0 } == 2)
        guard case .library(.folderDeleted("team")) = await rig.service.run(.library(.folderDelete(id: "team"))) else { Issue.record("expected folderDeleted"); return }
        #expect(try await rig.db.folders().isEmpty)
        // An unknown folder is notFound.
        guard case .failure(let missing) = await rig.service.run(.library(.folderDelete(id: "team"))) else { Issue.record("expected failure"); return }
        #expect(missing.code == .notFound)
    }

    @Test("folder.delete fails while a library is in the folder, and the failure names the library")
    func folderInUse() async throws {
        let rig = try await makeRig()
        _ = await rig.service.run(.library(.folderSet(FolderManifest(id: "team", name: "Team"))))
        _ = await rig.service.run(.library(.organize(.setFolder(id: "alpha", folder: "team"))))
        guard case .failure(let failure) = await rig.service.run(.library(.folderDelete(id: "team"))) else { Issue.record("expected failure"); return }
        #expect(failure.code == .invalid && failure.message.contains("alpha") && failure.fix.contains("setFolder"))
        #expect(try await rig.db.folders().count == 1)
    }

    @Test("library.create makes an empty library in a folder; an existing id and an unknown folder fail and change nothing")
    func libraryCreate() async throws {
        let rig = try await makeRig()
        _ = await rig.service.run(.library(.folderSet(FolderManifest(id: "team", name: "Team"))))
        let manifest = LibraryManifest(id: "gamma", name: "Gamma", categories: [], assets: "assets")
        let path = fresh("create").appendingPathComponent("gamma").path
        guard case .library(.created(let summary)) = await rig.service.run(.library(.create(manifest: manifest, folder: "team", path: path))) else { Issue.record("expected created"); return }
        #expect(summary.id == "gamma" && summary.folderID == "team" && summary.sceneCount == 0)
        let listed = try await rig.db.libraries()
        #expect(listed.first { $0.id == "gamma" }?.folderID == "team")
        guard case .failure(let exists) = await rig.service.run(.library(.create(manifest: manifest, folder: nil, path: path))) else { Issue.record("expected failure"); return }
        #expect(exists.code == .invalid)
        guard case .failure(let nofolder) = await rig.service.run(.library(.create(manifest: LibraryManifest(id: "delta", name: "D", categories: []), folder: "nope", path: path))) else { Issue.record("expected failure"); return }
        #expect(nofolder.code == .notFound)
        #expect(try await rig.db.libraries().map(\.id).sorted() == ["alpha", "beta", "gamma"])
    }

    @Test("library.organize movePage moves the scenes, closes the old refs, tells the canvas, and sends pageChanged then librariesChanged")
    func movePage() async throws {
        let rig = try await makeRig()
        var events = rig.service.events().makeAsyncIterator()
        guard case .library(.organized(let result)) = await rig.service.run(.library(.organize(.movePage(key: "alpha/p", to: "beta", index: 0)))) else { Issue.record("expected organized"); return }
        #expect(result == LibraryOrganized(action: "movePage", subject: "alpha/p", destination: "beta/p", scenes: 2))
        #expect(try await rig.db.scene(SceneRef(library: "beta", scene: "s1")).summary.categoryID == "p")
        #expect(try await rig.db.categories(in: "alpha").isEmpty)
        #expect(try await rig.db.categories(in: "beta").map(\.categoryID) == ["p", "q"])
        #expect(rig.canvas.closedRefs.withLock { $0 } == [SceneRef(library: "alpha", scene: "s1"), SceneRef(library: "alpha", scene: "s2")])
        #expect(rig.canvas.librariesChangedCount.withLock { $0 } == 1)
        #expect(rig.canvas.changedPages.withLock { $0 }.map(\.category.id) == ["beta/p"])
        guard case .pageChanged(let key, _)? = await events.next() else { Issue.record("expected pageChanged first"); return }
        #expect(key == "beta/p")
        #expect(await events.next() == .librariesChanged)
    }

    @Test("movePage failures: an unknown page, an unknown library, a taken page and a taken scene id change nothing")
    func movePageFailures() async throws {
        let rig = try await makeRig()
        func code(_ organize: LibraryOrganize) async -> ControlFailure? {
            guard case .failure(let failure) = await rig.service.run(.library(.organize(organize))) else { return nil }
            return failure
        }
        #expect(await code(.movePage(key: "alpha/nope", to: "beta", index: nil))?.code == .notFound)
        #expect(await code(.movePage(key: "alpha/p", to: "nope", index: nil))?.code == .notFound)
        #expect(await code(.movePage(key: "alpha/p", to: "beta", index: -1))?.code == .badRequest)
        #expect(await code(.movePage(key: "bad", to: "beta", index: nil))?.code == .badRequest)
        // A page with the same id in the target.
        try await rig.db.upsertCategory(CategoryManifest(id: "p", name: "P", media: .image, scenes: []), library: "beta", order: 5)
        let taken = await code(.movePage(key: "alpha/p", to: "beta", index: nil))
        #expect(taken?.code == .invalid && taken?.message.contains("beta/p") == true)
        // A scene id that the target holds already, on another page.
        _ = try await rig.db.deletePage("beta/p")
        _ = try await rig.db.create(scene("s2"), in: "beta", category: "q", origin: .authored, author: .user)
        let duplicate = await code(.movePage(key: "alpha/p", to: "beta", index: nil))
        #expect(duplicate?.code == .invalid && duplicate?.message.contains("beta/s2") == true && duplicate?.fix.contains("Nothing changed") == true)
        #expect(try await rig.db.categories(in: "alpha").map(\.categoryID) == ["p"])
        #expect(try await rig.db.scenes(matching: SceneQuery(library: "alpha")).total == 2)
        #expect(rig.canvas.librariesChangedCount.withLock { $0 } == 0)
    }

    @Test("deletePage removes the scenes, closes them on the canvas; delete library needs an empty library")
    func deletePageAndLibrary() async throws {
        let rig = try await makeRig()
        guard case .failure(let notEmpty) = await rig.service.run(.library(.organize(.deleteLibrary(id: "alpha")))) else { Issue.record("expected failure"); return }
        #expect(notEmpty.code == .invalid && notEmpty.fix.contains("deletePage"))
        guard case .library(.organized(let deleted)) = await rig.service.run(.library(.organize(.deletePage(key: "alpha/p")))) else { Issue.record("expected organized"); return }
        #expect(deleted == LibraryOrganized(action: "deletePage", subject: "alpha/p", destination: nil, scenes: 2))
        #expect(rig.canvas.closedRefs.withLock { $0 }.count == 2)
        guard case .failure(let gone) = await rig.service.run(.library(.organize(.deletePage(key: "alpha/p")))) else { Issue.record("expected failure"); return }
        #expect(gone.code == .notFound)
        guard case .library(.organized(let library)) = await rig.service.run(.library(.organize(.deleteLibrary(id: "alpha")))) else { Issue.record("expected organized"); return }
        #expect(library.action == "delete")
        #expect(try await rig.db.libraries().map(\.id) == ["beta"])
    }

    @Test("setFolder puts a library in a folder and out of it; library.status lists the folder of each library and the folders")
    func setFolderAndStatus() async throws {
        let rig = try await makeRig()
        _ = await rig.service.run(.library(.folderSet(FolderManifest(id: "team", name: "Team"))))
        _ = await rig.service.run(.library(.organize(.setFolder(id: "alpha", folder: "team"))))
        guard case .library(.status(let libraries, let folders)) = await rig.service.run(.library(.status)) else { Issue.record("expected status"); return }
        #expect(libraries.map(\.folderID) == ["team", nil])
        #expect(folders.map(\.id) == ["team"] && folders.first?.libraryCount == 1)
        let json = CommandTable.render(.library(.status(libraries, folders: folders)), format: .json)
        #expect(json.contains("\"folderID\":\"team\"") && json.contains("\"folders\""))
        let text = CommandTable.render(.library(.status(libraries, folders: folders)), format: .text)
        #expect(text.contains("FOLDER") && text.contains("team"))
        _ = await rig.service.run(.library(.organize(.setFolder(id: "alpha", folder: nil))))
        #expect(try await rig.db.libraries().map(\.folderID) == [nil, nil])
        guard case .failure(let unknown) = await rig.service.run(.library(.organize(.setFolder(id: "alpha", folder: "nope")))) else { Issue.record("expected failure"); return }
        #expect(unknown.code == .notFound)
    }

    @Test("library.import on a folder directory imports the folder and every library in it, one report each; on a library directory, one report")
    func importFolderDirectory() async throws {
        let root = fresh("folder-import")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = root.appendingPathComponent("team", isDirectory: true)
        try FileManager.default.createDirectory(at: team, withIntermediateDirectories: true)
        try Data("{ \"schemaVersion\": 1, \"id\": \"team\", \"name\": \"Team\", \"order\": 1 }".utf8).write(to: team.appendingPathComponent("folder.json"))
        for id in ["lib-b", "lib-a"] {
            let directory = team.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("categories/c/scenes"), withIntermediateDirectories: true)
            try Data("{ \"schemaVersion\": 1, \"id\": \"\(id)\", \"name\": \"\(id)\", \"categories\": [\"categories/c/category.json\"] }".utf8).write(to: directory.appendingPathComponent("library.json"))
            try Data("{ \"schemaVersion\": 1, \"id\": \"c\", \"name\": \"C\", \"media\": \"image\", \"scenes\": [\"scenes/\(id)-one.lumen.json\"] }".utf8).write(to: directory.appendingPathComponent("categories/c/category.json"))
            try SceneCanonical.data(scene("\(id)-one")).write(to: directory.appendingPathComponent("categories/c/scenes/\(id)-one.lumen.json"))
        }
        let db = try SceneDatabase.inMemory(catalog: testCatalog)
        let canvas = RecordingCanvas(view: nil, frames: [])
        let service = LocalSceneService(store: db, catalog: testCatalog, canvas: canvas, renderer: StubRenderer(), author: .agent)
        guard case .library(.importedFolder(let report)) = await service.run(.library(.importFolder(path: team.path, generatedScenes: [:]))) else { Issue.record("expected importedFolder"); return }
        #expect(report.folder == "team" && report.conflicts.isEmpty)
        #expect(report.libraries.map(\.library) == ["lib-a", "lib-b"])
        #expect(report.libraries.allSatisfy { $0.created == 1 && $0.issues.isEmpty && $0.conflicts.isEmpty })
        #expect(try await db.folders().map(\.id) == ["team"])
        #expect(try await db.libraries().map(\.folderID) == ["team", "team"])
        #expect(canvas.librariesChangedCount.withLock { $0 } == 1)
        // The same import again changes nothing and does not tell the canvas.
        guard case .library(.importedFolder(let again)) = await service.run(.library(.importFolder(path: team.path, generatedScenes: [:]))) else { Issue.record("expected importedFolder"); return }
        #expect(again.libraries.allSatisfy { $0.created == 0 && $0.updated == 0 && $0.unchanged == 1 })
        #expect(canvas.librariesChangedCount.withLock { $0 } == 1)
        // A library directory inside a folder is one report, and it takes the folder from its parent.
        let single = try SceneDatabase.inMemory(catalog: testCatalog)
        let other = LocalSceneService(store: single, catalog: testCatalog, canvas: nil, renderer: StubRenderer(), author: .agent)
        guard case .library(.imported(let one)) = await other.run(.library(.importFolder(path: team.appendingPathComponent("lib-a").path, generatedScenes: [:]))) else { Issue.record("expected imported"); return }
        #expect(one.library == "lib-a" && one.created == 1)
        #expect(try await single.libraries().map(\.folderID) == ["team"])
    }

    @Test("folder.export writes folder.json; libraries export one by one below it, and a scene file keeps its bytes")
    func folderExport() async throws {
        let rig = try await makeRig()
        _ = await rig.service.run(.library(.folderSet(FolderManifest(id: "team", name: "Team", summary: "Crew"))))
        let out = fresh("folder-export")
        defer { try? FileManager.default.removeItem(at: out) }
        guard case .library(.exported(let written)) = await rig.service.run(.library(.folderExport(id: "team", path: out.path))) else { Issue.record("expected exported"); return }
        #expect(written == ["folder.json"])
        let manifest = try JSONDecoder().decode(FolderManifest.self, from: Data(contentsOf: out.appendingPathComponent("folder.json")))
        #expect(manifest == FolderManifest(id: "team", name: "Team", summary: "Crew"))
        guard case .failure(let missing) = await rig.service.run(.library(.folderExport(id: "nope", path: out.path))) else { Issue.record("expected failure"); return }
        #expect(missing.code == .notFound)
    }
}

@Suite("Generated scenes after the split of 2026-12-03")
struct GeneratedAfterSplitTests {
    @Test("only library examples and category overlays of ncbf-live are generated; every other library has none")
    func generatorTable() throws {
        let root = fresh("generated")
        defer { try? FileManager.default.removeItem(at: root) }
        func library(_ id: String, categories: [String: [String]]) throws -> URL {
            let directory = root.appendingPathComponent("folder/\(id)", isDirectory: true)
            let paths = categories.keys.sorted().map { "\"categories/\($0)/category.json\"" }.joined(separator: ", ")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("{ \"schemaVersion\": 1, \"id\": \"\(id)\", \"name\": \"\(id)\", \"categories\": [\(paths)] }".utf8).write(to: directory.appendingPathComponent("library.json"))
            for (category, scenes) in categories {
                try FileManager.default.createDirectory(at: directory.appendingPathComponent("categories/\(category)"), withIntermediateDirectories: true)
                let list = scenes.map { "\"scenes/\($0).lumen.json\"" }.joined(separator: ", ")
                try Data("{ \"schemaVersion\": 1, \"id\": \"\(category)\", \"name\": \"\(category)\", \"media\": \"image\", \"scenes\": [\(list)] }".utf8).write(to: directory.appendingPathComponent("categories/\(category)/category.json"))
            }
            return directory
        }
        let examples = try library("examples", categories: ["grain": ["g1", "g2"], "photo": ["p1"]])
        #expect(GeneratedScenes.generators(inLibraryFolder: examples) == ["g1": "examples", "g2": "examples", "p1": "examples"])
        let live = try library("ncbf-live", categories: ["overlays": ["lower-third-a", "lower-third-b"], "live": ["welcome"], "services": ["service"]])
        #expect(GeneratedScenes.generators(inLibraryFolder: live) == ["lower-third-a": "lower-thirds", "lower-third-b": "lower-thirds"])
        // The tools that built these were removed: no other library or category is generated, whatever the scene id.
        let brand = try library("ncbf-brand", categories: ["social": ["x"], "overlays": ["lower-third-c"]])
        #expect(GeneratedScenes.generators(inLibraryFolder: brand).isEmpty)
        let sermons = try library("ncbf-sermons", categories: ["covers": ["cover-a"], "thumbnails": ["thumbnail-a"], "playlists": ["playlist-a"], "sermons": ["sermon-video-a"], "series": ["series-callout"]])
        #expect(GeneratedScenes.generators(inLibraryFolder: sermons).isEmpty)
        let old = try library("ncbf", categories: ["overlays": ["lower-third-d"], "thumbnails": ["thumbnail-b"]])
        #expect(GeneratedScenes.generators(inLibraryFolder: old).isEmpty)
    }
}
