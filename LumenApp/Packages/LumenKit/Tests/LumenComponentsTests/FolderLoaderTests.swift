import Foundation
import LumenComponents
import Testing

// I-APP-DB-4: a folder of design files groups libraries one level above the library. Real folders on disk; the loader reads both depths.

private func scratch(_ label: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("LumenFolders-\(label)-\(UUID().uuidString)", isDirectory: true)
}

/// A library directory with one empty category list. `directoryName` can differ from `id` to test the warning.
private func writeLibrary(_ id: String, in parent: URL, order: Int? = nil, directoryName: String? = nil) throws {
    let directory = parent.appendingPathComponent(directoryName ?? id, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let orderField = order.map { ", \"order\": \($0)" } ?? ""
    try Data("{ \"schemaVersion\": 1, \"id\": \"\(id)\", \"name\": \"\(id.uppercased())\", \"categories\": []\(orderField) }".utf8)
        .write(to: directory.appendingPathComponent("library.json"))
}

private func writeFolder(_ id: String, in parent: URL, order: Int? = nil, directoryName: String? = nil, json: String? = nil) throws -> URL {
    let directory = parent.appendingPathComponent(directoryName ?? id, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let orderField = order.map { ", \"order\": \($0)" } ?? ""
    let text = json ?? "{ \"schemaVersion\": 1, \"id\": \"\(id)\", \"name\": \"\(id.uppercased())\"\(orderField) }"
    try Data(text.utf8).write(to: directory.appendingPathComponent("folder.json"))
    return directory
}

@Suite("Folders of design files (real folders)")
struct FolderLoaderTests {
    @Test("a library directly under a root loads with no folder (the old layout)")
    func oldLayoutHasNoFolder() throws {
        let root = scratch("old")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeLibrary("alpha", in: root)
        let found = LibraryLoader.discover(in: [root])
        #expect(found.libraries.map(\.id) == ["alpha"])
        #expect(found.libraries.first?.folderID == nil)
        #expect(found.folders.isEmpty)
        #expect(found.issues.filter { $0.severity == .error }.isEmpty)
    }

    @Test("a folder directory is a folder, and each child with a library.json is a library in it")
    func folderGroupsItsLibraries() throws {
        let root = scratch("two")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = try writeFolder("team", in: root)
        try writeLibrary("team-a", in: team)
        try writeLibrary("team-b", in: team)
        try writeLibrary("loose", in: root)
        let found = LibraryLoader.discover(in: [root])
        #expect(Set(found.libraries.map(\.id)) == ["team-a", "team-b", "loose"])
        #expect(found.folders.map(\.id) == ["team"])
        #expect(found.folders.first?.folder.lastPathComponent == "team")
        let byID = Dictionary(uniqueKeysWithValues: found.libraries.map { ($0.id, $0.folderID) })
        #expect(byID["team-a"] == "team" && byID["team-b"] == "team")
        #expect(byID["loose"] == .some(nil))
        #expect(found.issues.filter { $0.severity == .error }.isEmpty)
    }

    @Test("a root that is itself a folder directory loads its libraries in the folder")
    func aFolderRoot() throws {
        let root = scratch("rootfolder")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = try writeFolder("team", in: root)
        try writeLibrary("team-a", in: team)
        let found = LibraryLoader.discover(in: [team])
        #expect(found.folders.map(\.id) == ["team"])
        #expect(found.libraries.map(\.id) == ["team-a"])
        #expect(found.libraries.first?.folderID == "team")
    }

    @Test("load(folder:) takes the folder from the parent directory")
    func loadReadsTheParent() throws {
        let root = scratch("parent")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = try writeFolder("team", in: root)
        try writeLibrary("team-a", in: team)
        try writeLibrary("loose", in: root)
        #expect(LibraryLoader.load(folder: team.appendingPathComponent("team-a")).library?.folderID == "team")
        #expect(LibraryLoader.load(folder: root.appendingPathComponent("loose")).library?.folderID == nil)
    }

    @Test("folders and libraries are sorted by order, then name")
    func orderThenName() throws {
        let root = scratch("order")
        defer { try? FileManager.default.removeItem(at: root) }
        for (id, order) in [("zeta", 1), ("alpha", 2), ("mid", nil)] as [(String, Int?)] { _ = try writeFolder(id, in: root, order: order) }
        let one = try writeFolder("one", in: root, order: 0)
        try writeLibrary("lib-late", in: one, order: 5)
        try writeLibrary("lib-first", in: one, order: 1)
        try writeLibrary("lib-none-b", in: one)
        try writeLibrary("lib-none-a", in: one)
        let found = LibraryLoader.discover(in: [root])
        #expect(found.folders.map(\.id) == ["one", "zeta", "alpha", "mid"])
        #expect(found.libraries.map(\.id) == ["lib-first", "lib-late", "lib-none-a", "lib-none-b"])
    }

    @Test("a library id that two directories use loads once; a second folder id is skipped with a warning")
    func duplicatesAreSkipped() throws {
        let root = scratch("dup")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFolder("team", in: root)
        try writeLibrary("same", in: first)
        let loose = root.appendingPathComponent("a-loose", isDirectory: true)
        try writeLibrary("same", in: root, directoryName: "a-loose")
        _ = loose
        let found = LibraryLoader.discover(in: [root])
        #expect(found.libraries.map(\.id) == ["same"])
        #expect(found.issues.contains { $0.severity == .warning && $0.message.contains("already loaded") })
    }

    @Test("a directory name that is not the id is a warning for a library in a folder")
    func directoryNameWarning() throws {
        let root = scratch("name")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = try writeFolder("team", in: root)
        try writeLibrary("team-a", in: team, directoryName: "other-name")
        let found = LibraryLoader.discover(in: [root])
        #expect(found.libraries.map(\.id) == ["team-a"])
        #expect(found.issues.contains { $0.severity == .warning && $0.message.contains("directory name") })
        #expect(found.issues.allSatisfy { $0.severity == .warning })
    }

    @Test("a bad folder.json is an error, and the libraries of that directory do not load")
    func badFolderManifest() throws {
        let root = scratch("bad")
        defer { try? FileManager.default.removeItem(at: root) }
        let bad = try writeFolder("bad", in: root, json: "{ \"schemaVersion\": 2, \"id\": \"bad\", \"name\": \"Bad\" }")
        try writeLibrary("inside", in: bad)
        let wrongID = try writeFolder("Wrong-ID", in: root, json: "{ \"schemaVersion\": 1, \"id\": \"Wrong ID\", \"name\": \"x\" }")
        _ = wrongID
        let found = LibraryLoader.discover(in: [root])
        #expect(found.folders.isEmpty && found.libraries.isEmpty)
        #expect(found.issues.filter { $0.severity == .error }.count == 2)
    }

    @Test("assetDirectory(forSceneFile:) finds the nearest library.json below a folder")
    func assetsBelowAFolder() throws {
        let root = scratch("assets")
        defer { try? FileManager.default.removeItem(at: root) }
        let team = try writeFolder("team", in: root)
        let library = team.appendingPathComponent("team-a", isDirectory: true)
        try FileManager.default.createDirectory(at: library.appendingPathComponent("categories/c/scenes"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: library.appendingPathComponent("assets/one"), withIntermediateDirectories: true)
        try Data("{ \"schemaVersion\": 1, \"id\": \"team-a\", \"name\": \"A\", \"categories\": [], \"assets\": \"assets\" }".utf8).write(to: library.appendingPathComponent("library.json"))
        let file = library.appendingPathComponent("categories/c/scenes/one.lumen.json")
        let found = LibraryLoader.assetDirectory(forSceneFile: file, sceneID: "one")
        #expect(found?.standardizedFileURL.path == library.appendingPathComponent("assets/one").standardizedFileURL.path)
    }
}
