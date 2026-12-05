import Foundation
import LumenComponents
import LumenEdit
import LumenStore

/// The parts of a page key `<library id>/<category id>`.
enum PageKey {
    static func parse(_ text: String) -> (library: String, category: String)? {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, LibraryLoader.isValidID(parts[0]), LibraryLoader.isValidID(parts[1]) else { return nil }
        return (parts[0], parts[1])
    }

    static func malformed(_ text: String) -> ControlFailure {
        ControlFailure(code: .badRequest, message: "\"\(text)\" is not a page key.", fix: "Write the page key as library/category, with lowercase letters, digits and `-`. Call page.get with no key to list the keys.")
    }
}

/// The geometry of the picture of a page, shared by the service (a size when the PNG header cannot be read) and the
/// offscreen renderer. The picture shows the page bounds plus a margin of 4% of the longer bounds edge on each side.
public enum PagePicture {
    /// The margin on each side, as a part of the longer edge of the bounds.
    public static let margin = 0.04

    public struct Layout: Equatable, Sendable {
        /// The size of the picture in pixels.
        public var width: Int
        public var height: Int
        /// Pixels in the picture for one scene pixel. It is at most 1.
        public var scale: Double
        /// The margin in scene pixels.
        public var pad: Double
        /// The top-left corner of the bounds, in scene pixels.
        public var originX: Double
        public var originY: Double

        /// The rectangle of a frame in picture pixels. `y` grows downward, as on the page.
        public func pixelRect(of rect: FrameRect) -> FrameRect {
            FrameRect(x: (rect.x - originX + pad) * scale, y: (rect.y - originY + pad) * scale, width: rect.width * scale, height: rect.height * scale)
        }
    }

    /// - Ensures: the longer edge is `min(maxEdge, longer edge of bounds)`, the margin included, so no frame is drawn above its
    ///   native size. Each edge is at least 1.
    public static func layout(bounds: FrameRect, maxEdge: Int) -> Layout {
        let long = max(bounds.width, bounds.height, 1)
        let pad = long * margin
        let paddedWidth = bounds.width + 2 * pad
        let paddedHeight = bounds.height + 2 * pad
        let target = min(Double(max(maxEdge, 1)), long)
        let scale = target / max(paddedWidth, paddedHeight)
        return Layout(width: max(1, Int((paddedWidth * scale).rounded())), height: max(1, Int((paddedHeight * scale).rounded())), scale: scale, pad: pad, originX: bounds.x, originY: bounds.y)
    }

    /// The bounds of a page: `page.bounds`, or the union of its frames, or nil for a page with no frame.
    public static func bounds(of page: PageSnapshot) -> FrameRect? {
        if let bounds = page.bounds { return bounds }
        guard let first = page.frames.first else { return nil }
        let minX = page.frames.map(\.rect.x).min() ?? first.rect.x
        let minY = page.frames.map(\.rect.y).min() ?? first.rect.y
        let maxX = page.frames.map(\.rect.maxX).max() ?? first.rect.maxX
        let maxY = page.frames.map(\.rect.maxY).max() ?? first.rect.maxY
        return FrameRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

// The handlers of the page requests. A library is a design file, a category is a page, a scene is a frame on its page.
// The frames of a page have an automatic grid; no request moves a frame.
extension LocalSceneService {
    /// The key of the `EditGate` turn of one page: `SceneRef(library: <library id>, scene: "page:<category id>")`.
    /// A scene id never holds `:` (`LibraryLoader.isValidID`), so a page turn cannot share a turn with a scene.
    /// - Requires: `key` is `<library id>/<category id>`.
    /// - Throws: `ControlFailure(.badRequest)` for a key that is not of that form.
    static func pageGateKey(_ key: String) throws -> SceneRef {
        guard let parts = PageKey.parse(key) else { throw PageKey.malformed(key) }
        return SceneRef(library: parts.library, scene: "page:\(parts.category)")
    }

    /// `.getPage(key:)`.
    /// - Ensures: with a key, `.page(store.page(key))`: the frames with their rectangles (the automatic grid at
    ///   `PageLayout.defaultAspect`, in scene pixels), scene digests, the bounds and the page `digest`.
    /// - Ensures: with nil, `.pages`: one `PageSummary` for each page of each library (`store.libraries()`, then
    ///   `store.pages(in:)`), in library order then page order, with NO frames in the summary.
    /// - Throws: `ControlFailure(.badRequest)` for a malformed key; `.notFound` for a page that does not exist.
    func getPage(_ key: String?) async throws -> ControlResponse {
        guard let key else { return .pages(try await pageSummaries()) }
        return .page(try await readPage(key))
    }

    private func pageSummaries() async throws -> [PageSummary] {
        var summaries: [PageSummary] = []
        for library in try await store.libraries() {
            for page in try await store.pages(in: library.id) {
                summaries.append(PageSummary(
                    key: page.category.id, library: library.id, name: page.category.name, media: page.category.media,
                    frameCount: page.frames.count, digest: page.digest))
            }
        }
        return summaries
    }

    /// `.showPage(key:)`.
    /// - Ensures: with no canvas, throws `ControlFailure(.unavailable)` whose `fix` says to open the Lumen app and run `page.show`
    ///   again (the reads work without the app).
    /// - Ensures: otherwise reads the page from the store (so an unknown key is `.notFound` with a `fix` that names `page.get`),
    ///   calls `canvas.show(page:)`, and returns `.shown(.page(key))`. It emits no event.
    func showPage(_ key: String) async throws -> ControlResponse {
        guard let canvas else {
            throw ControlFailure(code: .unavailable, message: "The Lumen app is not running, so no page can be shown.", fix: "Open the Lumen app, then run page.show again. page.get and page.render work without the app.")
        }
        _ = try await readPage(key)
        try await canvas.show(page: key)
        return .shown(.page(key))
    }

    /// `.renderPage(key:maxEdge:)`.
    /// - Ensures: `maxEdge` is clamped to `16...4096`. A page with no frame is `.invalid`.
    /// - Ensures: the picture ALWAYS comes from `renderer.png(ofPage:scenes:maxEdge:)` with the stored scene of each frame, so it
    ///   is the same picture with the app open or closed. The canvas is not asked.
    /// - Ensures: the page is read, then the scene of each frame is loaded, then the page is read again; when its digest changed in
    ///   between, the scenes are loaded again (once) for the newer page. The answered digest is the one of the page whose scenes
    ///   were drawn, as far as two reads can tell.
    /// - Ensures: returns `.pageImage(png:width:height:digest:)` with the real PNG size and the digest of the page that it shows.
    func renderPage(_ key: String, maxEdge: Int) async throws -> ControlResponse {
        let edge = min(max(maxEdge, 16), 4096)
        var page = try await readPage(key)
        var scenes = try await frameScenes(of: page)
        let again = try await readPage(key)
        if again.digest != page.digest {
            page = again
            scenes = try await frameScenes(of: page)
        }
        guard let bounds = PagePicture.bounds(of: page), !page.frames.isEmpty else {
            throw ControlFailure(code: .invalid, message: "The page \(key) has no frame, so there is nothing to draw.", fix: "Create a scene in the category with scene.create, then run page.render again.")
        }
        let png = try await renderer.png(ofPage: page, scenes: scenes, maxEdge: edge)
        let layout = PagePicture.layout(bounds: bounds, maxEdge: edge)
        let size = PNGSize.of(png) ?? (layout.width, layout.height)
        return .pageImage(png: png, width: size.width, height: size.height, digest: page.digest)
    }

    /// The stored scene of each frame of `page`, in frame order.
    private func frameScenes(of page: PageSnapshot) async throws -> [StoredScene] {
        var scenes: [StoredScene] = []
        for frame in page.frames { scenes.append(try await store.scene(frame.ref)) }
        return scenes
    }

    // MARK: Page turns

    /// The page of `key` from the store.
    /// - Throws: `.badRequest` for a malformed key, `.notFound` (with a `fix` that names `page.get`) for an unknown page.
    private func readPage(_ key: String) async throws -> PageSnapshot {
        _ = try Self.pageGateKey(key)
        return try await unknownPage(key) { try await self.store.page(key) }
    }

    /// Runs `body` and turns an unknown library or category into `.notFound` with a `fix` that names `page.get`.
    private func unknownPage<T>(_ key: String, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch StoreError.unknownLibrary(_), StoreError.unknownCategory(_) {
            throw ControlFailure(code: .notFound, message: "No page \"\(key)\".", fix: "Call page.get with no key to list the pages, then send one of their keys.")
        }
    }

    /// Runs `work` inside the page turn of each of `keys` (each key once, in the order of the gate keys, nested). A key that is
    /// not of the form of a page key has no turn: the store then rejects the request.
    /// - Ensures: every request that changes the scene list of a page or the size of a frame takes the page turn: `createScene`,
    ///   `organize` (move: the page that lost the frame, then the page that got it; delete), an edit that changes the canvas size,
    ///   and a library import (one turn for each page that it changed): store change, then `store.page(key)`, then
    ///   `canvas?.pageChanged(snapshot)`, then the events. The canvas so hears the snapshots of one page in commit order.
    /// - Ensures: lock order: a request that holds a scene turn takes the page turn INSIDE it (scene first, then page). No
    ///   request takes a scene turn while it holds a page turn (`EditGate` states the rule). A request that needs more than one
    ///   page turn takes them in the order of the gate keys, so two such requests cannot wait for each other.
    func inPageTurns<T: Sendable>(_ keys: [String], _ work: @Sendable () async throws -> T) async throws -> T {
        let refs = Set(keys.compactMap { try? Self.pageGateKey($0) }).sorted { $0.description < $1.description }
        return try await turns(refs[...], work)
    }

    private func turns<T: Sendable>(_ refs: ArraySlice<SceneRef>, _ work: @Sendable () async throws -> T) async throws -> T {
        guard let first = refs.first else { return try await work() }
        let rest = refs.dropFirst()
        let result = await gate.run(first) { () async -> Result<T, ControlFailure> in
            do { return .success(try await self.turns(rest, work)) } catch { return .failure(ControlFailure.describing(error)) }
        }
        return try result.get()
    }

    /// Reads the page after a committed change and tells the canvas. Call it inside the page turn.
    /// - Returns: the snapshot, or nil when the read fails (the change is stored already, so the request does not fail).
    func announcePage(_ key: String) async -> PageSnapshot? {
        guard let snapshot = try? await store.page(key) else { return nil }
        await canvas?.pageChanged(snapshot)
        return snapshot
    }

    /// Emits `.pageChanged` for each page, in order.
    func emitPageChanged(_ pages: [PageSnapshot]) {
        for page in pages { emit(.pageChanged(key: page.category.id, digest: page.digest)) }
    }
}

// MARK: Library import

extension LocalSceneService {
    /// Imports a library folder and tells the canvas of each page that the import changed (`ImportReport` lists no page, so the
    /// page digests of the library are compared before and after).
    /// - Ensures: the page turns of the pages that the library has before the import are held during the import (in the order of
    ///   the gate keys); the changed ones among them are announced inside their turn. A page that the import creates is announced
    ///   in its own turn after the others are released, so no request holds one page turn and waits for another out of order.
    func importTurn(folder: URL, generatedScenes: [String: String]) async throws -> ImportReport {
        var before: [PageSnapshot] = []
        if let library = Self.libraryID(in: folder), let pages = try? await store.pages(in: library) { before = pages }
        let digests = Dictionary(before.map { ($0.category.id, $0.digest) }, uniquingKeysWith: { first, _ in first })
        let (report, fresh) = try await inPageTurns(Array(digests.keys)) { () async throws -> (ImportReport, [String]) in
            let report = try await self.store.importLibrary(from: folder, author: .importer, generatedScenes: generatedScenes)
            let after = (try? await self.store.pages(in: report.library)) ?? []
            var held: [PageSnapshot] = []
            var fresh: [String] = []
            for page in after where digests[page.category.id] != page.digest {
                if digests[page.category.id] == nil { fresh.append(page.category.id) } else { held.append(page) }
            }
            for page in held { await self.canvas?.pageChanged(page) }
            self.emitPageChanged(held)
            return (report, fresh)
        }
        for key in fresh {
            let page = try await inPageTurns([key]) { await self.announcePage(key) }
            emitPageChanged(page.map { [$0] } ?? [])
        }
        return report
    }

    private static func libraryID(in folder: URL) -> String? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(LibraryManifest.fileName)) else { return nil }
        return (try? JSONDecoder().decode(LibraryManifest.self, from: data))?.id
    }
}
