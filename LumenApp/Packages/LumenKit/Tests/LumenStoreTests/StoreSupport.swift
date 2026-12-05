import Foundation
import LumenComponents
import LumenEdit
import Synchronization

@testable import LumenStore

// Fixtures that the revise tests share: a catalog, documents, library folders on disk, and a heap sampler.

let reviseCatalog = ComponentCatalog(common: [], components: [ComponentSpec(name: "Group", props: [])])

func reviseDocument(_ id: String, name: String? = nil, summary: String = "A scene.") -> SceneDocument {
    SceneDocument(
        id: id,
        meta: SceneMeta(name: name ?? id, summary: summary, kind: .still, tags: ["test"]),
        canvas: CanvasSettings(width: 1920, height: 1080),
        root: SceneNode(type: "Group", id: "root")
    )
}

func reviseFolder(_ label: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("LumenRevise-\(label)-\(UUID().uuidString)", isDirectory: true)
}

/// One category of a library folder: its `category.json` path and the ids of its scenes, in order.
struct FolderCategory {
    var id: String
    var path: String
    var scenes: [String]

    init(_ id: String, path: String? = nil, scenes: [String]) {
        self.id = id
        self.path = path ?? "categories/\(id)/category.json"
        self.scenes = scenes
    }

    var folder: String { path.split(separator: "/").dropLast().joined(separator: "/") }
    func scenePath(_ scene: String) -> String { "\(folder)/scenes/\(scene).lumen.json" }
}

/// Writes a library folder: `library.json`, a `category.json` for each category, and a scene file for each scene.
/// `assets` is the `assets` field of `library.json`.
func writeReviseLibrary(_ id: String = "lib", categories: [FolderCategory], assets: String? = nil, at place: URL? = nil) throws -> URL {
    let folder = place ?? reviseFolder("lib")
    try writeLibraryJSON(id, categories: categories, assets: assets, in: folder)
    for category in categories {
        try writeCategoryJSON(category, in: folder)
        for scene in category.scenes { try writeReviseScene(scene, in: category, folder: folder) }
    }
    return folder
}

func writeLibraryJSON(_ id: String = "lib", categories: [FolderCategory], assets: String? = nil, in folder: URL) throws {
    let paths = categories.map { "\"\($0.path)\"" }.joined(separator: ", ")
    let assetsField = assets.map { ", \"assets\": \"\($0)\"" } ?? ""
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("{ \"schemaVersion\": 1, \"id\": \"\(id)\", \"name\": \"Lib\", \"categories\": [\(paths)]\(assetsField) }".utf8)
        .write(to: folder.appendingPathComponent("library.json"))
}

func writeCategoryJSON(_ category: FolderCategory, in folder: URL) throws {
    let scenes = category.scenes.map { "\"scenes/\($0).lumen.json\"" }.joined(separator: ", ")
    let url = folder.appendingPathComponent(category.path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("{ \"schemaVersion\": 1, \"id\": \"\(category.id)\", \"name\": \"\(category.id)\", \"media\": \"image\", \"scenes\": [\(scenes)] }".utf8).write(to: url)
}

func writeReviseScene(_ id: String, name: String? = nil, in category: FolderCategory, folder: URL) throws {
    let url = folder.appendingPathComponent(category.scenePath(id))
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try SceneCanonical.data(reviseDocument(id, name: name)).write(to: url)
}

func reviseCommit(_ db: SceneDatabase, _ document: SceneDocument, to name: String, library: String = "lib") async throws -> (summary: SceneSummary, document: SceneDocument) {
    let ref = SceneRef(library: library, scene: document.id)
    let forward: [SceneOp] = [.setMeta(SceneMeta(name: name, summary: document.meta?.summary ?? "", kind: .still, tags: document.meta?.tags ?? []))]
    let edit = SceneEdit(label: "Rename", expectedDigest: SceneDigest.of(document), ops: forward)
    let outcome = try SceneEditor.apply(edit, to: document, catalog: reviseCatalog)
    let summary = try await db.commit(outcome, forward: forward, label: "Rename", author: .user, to: ref, expecting: SceneDigest.of(document))
    return (summary, outcome.document)
}

// MARK: Heap

/// Heap bytes in use now, from the malloc zones of this process.
func heapInUse() -> Int {
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    return stats.size_in_use
}

/// Samples `heapInUse()` on a thread while `body` runs.
/// - Returns: the highest sample minus the heap before, in bytes.
func peakHeapGrowth(during body: () async throws -> Void) async rethrows -> Int {
    let base = heapInUse()
    let peak = Mutex(base)
    let running = Mutex(true)
    let sampler = Thread {
        while running.withLock({ $0 }) {
            let now = heapInUse()
            peak.withLock { $0 = max($0, now) }
            usleep(100)
        }
    }
    sampler.start()
    defer { running.withLock { $0 = false } }
    try await body()
    return peak.withLock { $0 } - base
}
