import Foundation
import LumenComponents
import LumenEdit
import Testing

@testable import LumenStore

// Contract tests for pages and frames (`SceneDatabase+Pages.swift`, I-APP-PAGE-1, I-APP-DB-3). Nothing stores a place: the store computes
// the frames with `PageLayout.automatic(_:aspect:)` at `PageLayout.defaultAspect`. Real SwiftData engine and real files; no mocks.

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
private let librariesRoot = repoRoot.appendingPathComponent("Libraries", isDirectory: true)

private func sized(_ id: String, width: Int = 1920, height: Int = 1080) -> SceneDocument {
    SceneDocument(
        id: id,
        meta: SceneMeta(name: id, summary: "A scene.", kind: .still, tags: ["test"]),
        canvas: CanvasSettings(width: width, height: height),
        root: SceneNode(type: "Group", id: "root")
    )
}

/// A store with the library `lib` and two categories, `a` and `b`; `a` holds the scenes `a1 ... a<count>`, all 1920 x 1080.
private func pagesStore(count: Int = 5) async throws -> SceneDatabase {
    let db = try SceneDatabase.inMemory(catalog: reviseCatalog)
    try await db.upsertLibrary(
        LibraryManifest(id: "lib", name: "Lib", categories: ["categories/a/category.json", "categories/b/category.json"]),
        rootKind: "user", assetRoot: "lib"
    )
    try await db.upsertCategory(CategoryManifest(id: "a", name: "A", media: .image, scenes: []), library: "lib", order: 0)
    try await db.upsertCategory(CategoryManifest(id: "b", name: "B", media: .image, scenes: []), library: "lib", order: 1)
    for index in 1...max(count, 1) where index <= count {
        _ = try await db.create(sized("a\(index)"), in: "lib", category: "a", origin: .authored, author: .user)
    }
    return db
}

private func frames(of page: PageSnapshot) -> [PageFrame] {
    page.frames.map { PageFrame(sceneID: $0.ref.scene, rect: $0.rect) }
}

private func rects(of page: PageSnapshot) -> [String: FrameRect] {
    Dictionary(uniqueKeysWithValues: page.frames.map { ($0.ref.scene, $0.rect) })
}

private func noOverlap(_ page: PageSnapshot) -> Bool {
    PageLayout.overlaps(in: frames(of: page)).isEmpty
}

private func tempFolder(_ label: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("LumenPages-\(label)-\(UUID().uuidString)", isDirectory: true)
}

/// Commits `ops` to scene `id` as one edit.
private func commitOps(_ db: SceneDatabase, _ id: String, _ forward: [SceneOp]) async throws {
    let ref = SceneRef(library: "lib", scene: id)
    let document = try await db.scene(ref).document
    let edit = SceneEdit(label: "Edit", expectedDigest: SceneDigest.of(document), ops: forward)
    let outcome = try SceneEditor.apply(edit, to: document, catalog: reviseCatalog)
    _ = try await db.commit(outcome, forward: forward, label: "Edit", author: .user, to: ref, expecting: SceneDigest.of(document))
}

private func resize(_ db: SceneDatabase, _ id: String, width: Int, height: Int) async throws {
    try await commitOps(db, id, [.setCanvas(CanvasSettings(width: width, height: height))])
}

@Suite struct StorePageTests {
    @Test("the page of 5 scenes of one size is the automatic grid at the default aspect")
    func automaticPage() async throws {
        let db = try await pagesStore()
        let page = try await db.page("lib/a")
        #expect(page.frames.map(\.ref.scene) == ["a1", "a2", "a3", "a4", "a5"])
        #expect(page.frames.allSatisfy { $0.rect.width == 1920 && $0.rect.height == 1080 })
        #expect(noOverlap(page))
        let sizes = page.frames.map { FrameSize(sceneID: $0.ref.scene, width: 1920, height: 1080) }
        #expect(frames(of: page) == PageLayout.automatic(sizes, aspect: PageLayout.defaultAspect))
        #expect(page.frames[0].rect.x == 0 && page.frames[0].rect.y == 0)
        #expect(page.bounds == PageLayout.bounds(of: frames(of: page)))
        #expect(page.digest == PageDigest.of(frames(of: page)))
        #expect(page.category.id == "lib/a")
        #expect(try await db.pages(in: "lib").map(\.category.id) == ["lib/a", "lib/b"])
        #expect(try await db.page("lib/b").frames.isEmpty)
        await #expect(throws: StoreError.unknownCategory("zzz")) { _ = try await db.page("lib/zzz") }
    }

    @Test("a page of mixed sizes has the rects of PageLayout.automatic at the default aspect, and is not one column")
    func mixedSizesPage() async throws {
        let db = try await pagesStore(count: 0)
        let sizes: [(String, Int, Int)] = [("m1", 1500, 500), ("m2", 2560, 1440), ("m3", 2880, 400), ("m4", 3600, 600), ("m5", 851, 315)]
        for (id, width, height) in sizes {
            _ = try await db.create(sized(id, width: width, height: height), in: "lib", category: "a", origin: .authored, author: .user)
        }
        let page = try await db.page("lib/a")
        let expected = PageLayout.automatic(sizes.map { FrameSize(sceneID: $0.0, width: $0.1, height: $0.2) }, aspect: PageLayout.defaultAspect)
        #expect(frames(of: page) == expected)
        #expect(Set(page.frames.map(\.rect.y)).count < 5)
        #expect(noOverlap(page))
        #expect(try await db.pages(in: "lib").first == page)
    }

    @Test("the digest has the scene ids in order and the width and height of each frame, and no position")
    func digestRule() async throws {
        let db = try await pagesStore(count: 3)
        let page = try await db.page("lib/a")
        let bySize = page.frames.map { PageFrame(sceneID: $0.ref.scene, rect: FrameRect(x: 99, y: 99, width: $0.rect.width, height: $0.rect.height)) }
        #expect(page.digest == PageDigest.of(bySize))
    }

    @Test("create, delete, move and a size change change the page digest; another scene edit does not")
    func digestChanges() async throws {
        let db = try await pagesStore(count: 3)
        var digest = try await db.page("lib/a").digest
        func changed(_ label: String) async throws {
            let next = try await db.page("lib/a").digest
            #expect(next != digest, "\(label)")
            digest = next
        }
        _ = try await db.create(sized("a4"), in: "lib", category: "a", origin: .authored, author: .user)
        try await changed("create")
        try await resize(db, "a2", width: 960, height: 540)
        try await changed("a size change")
        try await db.move(SceneRef(library: "lib", scene: "a4"), toCategory: "a", index: 0)
        try await changed("a reorder")
        try await db.delete(SceneRef(library: "lib", scene: "a3"))
        try await changed("delete")
        try await db.move(SceneRef(library: "lib", scene: "a2"), toCategory: "b", index: nil)
        try await changed("a move to another page")
        #expect(try await db.page("lib/b").frames.map(\.ref.scene) == ["a2"])

        // A rename and a change of the frame rate keep the size of every frame, so the digest stays.
        let kept = try await db.page("lib/a")
        _ = try await reviseCommit(db, sized("a1"), to: "Renamed", library: "lib")
        try await commitOps(db, "a1", [.setCanvas(CanvasSettings(width: 1920, height: 1080, fps: 60))])
        let after = try await db.page("lib/a")
        #expect(after.digest == kept.digest)
        let before = try #require(kept.frames.first { $0.ref.scene == "a1" })
        let now = try #require(after.frames.first { $0.ref.scene == "a1" })
        #expect(now.sceneDigest != before.sceneDigest)
    }

    @Test("undo and revert of a size change give the page digest back")
    func undoAndRevertResize() async throws {
        let db = try await pagesStore(count: 3)
        let start = try await db.page("lib/a")
        let ref = SceneRef(library: "lib", scene: "a1")
        try await resize(db, "a1", width: 6000, height: 3000)
        let grown = try await db.page("lib/a")
        #expect(grown.digest != start.digest && rects(of: grown)["a1"]?.width == 6000 && noOverlap(grown))
        _ = try await db.undo(ref, author: .user, expecting: try await db.summary(ref).digest)
        #expect(try await db.page("lib/a") == start)
        try await resize(db, "a1", width: 7000, height: 4000)
        _ = try await db.revert(ref, toRevision: 1, author: .user, expecting: try await db.summary(ref).digest)
        #expect(try await db.page("lib/a") == start)
    }

    @Test("a page key without a category part is an unknown category; an unknown library is an unknown library")
    func keyErrors() async throws {
        let db = try await pagesStore(count: 1)
        await #expect(throws: StoreError.unknownCategory("lib")) { _ = try await db.page("lib") }
        await #expect(throws: StoreError.unknownLibrary("nope")) { _ = try await db.page("nope/a") }
        await #expect(throws: StoreError.unknownLibrary("nope")) { _ = try await db.pages(in: "nope") }
    }

    @Test("import creates scenes as the last frames of their page")
    func importCreatesFrames() async throws {
        let db = try await pagesStore(count: 3)
        let folder = tempFolder("create")
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await db.exportLibrary("lib", to: folder)
        let category = FolderCategory("a", scenes: ["a1", "a2", "a3", "a4"])
        try writeReviseScene("a4", in: category, folder: folder)
        try writeCategoryJSON(category, in: folder)
        let before = try await db.page("lib/a")
        _ = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        let page = try await db.page("lib/a")
        #expect(page.frames.map(\.ref.scene) == ["a1", "a2", "a3", "a4"])
        #expect(page.digest != before.digest && noOverlap(page))
    }

    @Test("a canvas.json in a library folder is ignored by import and never written, changed or deleted by export")
    func canvasFileIsIgnored() async throws {
        let db = try await pagesStore(count: 3)
        let folder = tempFolder("canvasfile")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try await db.exportLibrary("lib", to: folder)
        #expect(!first.contains("canvas.json"))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("canvas.json").path))

        // An old file with places, and a file that is not JSON: neither one is an issue, a conflict or a change.
        let old = Data(#"{"schemaVersion":1,"pages":[{"id":"a","frames":{"a1":{"x":0,"y":0},"a2":{"x":0,"y":0},"a3":{"x":0,"y":0}}}]}"#.utf8)
        for bytes in [old, Data("not json".utf8)] {
            let url = folder.appendingPathComponent("canvas.json")
            try bytes.write(to: url)
            let before = try await db.page("lib/a")
            let report = try await db.importLibrary(from: folder, author: .importer, generatedScenes: [:])
            #expect(report.issues.isEmpty && report.conflicts.isEmpty && report.created == 0 && report.updated == 0)
            #expect(try await db.page("lib/a") == before)
            #expect(noOverlap(before))
            #expect(try await db.exportLibrary("lib", to: folder).isEmpty)
            #expect(try Data(contentsOf: url) == bytes)
            #expect(try await db.drift(of: "lib", against: folder).isEmpty)
        }
    }

    @Test("export writes no canvas.json after any page edit, and import of the export gives the same pages")
    func exportRoundTrip() async throws {
        let db = try await pagesStore(count: 3)
        try await resize(db, "a2", width: 960, height: 540)
        _ = try await db.create(sized("b1"), in: "lib", category: "b", origin: .authored, author: .user)
        let folder = tempFolder("roundtrip")
        defer { try? FileManager.default.removeItem(at: folder) }
        let written = try await db.exportLibrary("lib", to: folder)
        #expect(!written.contains("canvas.json"))
        let other = try SceneDatabase.inMemory(catalog: reviseCatalog)
        let report = try await other.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        #expect(report.issues.isEmpty && report.conflicts.isEmpty)
        let theirs = try await other.pages(in: "lib").map { $0.frames }
        let ours = try await db.pages(in: "lib").map { $0.frames }
        #expect(theirs == ours)
        #expect(try await other.drift(of: "lib", against: folder).isEmpty)
    }

    @Test("the shipped libraries give one page for each category with no overlap, import with no issue, and export byte-identical with no canvas.json")
    func shippedLibraries() async throws {
        let catalogURL = repoRoot.appendingPathComponent("Packages/LumenKit/Sources/LumenEdit/Resources/components.v1.json")
        let catalog = try ComponentCatalog.decode(Data(contentsOf: catalogURL))
        let location = StoreLocation(directory: tempFolder("store"), seedLibrariesDirectory: librariesRoot)
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let db = try SceneDatabase.open(location, role: .writer, catalog: catalog)
        var all: [PageSnapshot] = []
        var categories = 0
        for shipped in ShippedData.libraries {
            let id = shipped.id
            let report = try await db.importLibrary(from: shipped.directory, author: .importer, generatedScenes: [:])
            #expect(report.issues.isEmpty && report.conflicts.isEmpty, "\(id)")
            let pages = try await db.pages(in: id)
            all += pages
            for page in pages {
                #expect(noOverlap(page), "\(page.category.id)")
                #expect(frames(of: page) == PageLayout.automatic(page.frames.map { FrameSize(sceneID: $0.ref.scene, width: Int($0.rect.width), height: Int($0.rect.height)) }, aspect: PageLayout.defaultAspect))
            }
            let out = tempFolder("export-\(id)")
            defer { try? FileManager.default.removeItem(at: out) }
            _ = try await db.exportLibrary(id, to: out)
            #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("canvas.json").path))
            #expect(try await db.drift(of: id, against: shipped.directory).isEmpty)
            let source = shipped.directory
            categories += try await db.categories(in: id).count
            for path in (FileManager.default.enumerator(atPath: source.path)?.compactMap { $0 as? String } ?? []) where path.hasSuffix(".json") {
                let written = out.appendingPathComponent(path)
                if FileManager.default.fileExists(atPath: written.path) {
                    #expect(try Data(contentsOf: written) == (try Data(contentsOf: source.appendingPathComponent(path))), "\(path)")
                }
            }
        }
        #expect(all.count == categories)
    }
}
