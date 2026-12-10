import Foundation
import LumenComponents
import LumenEdit
import LumenStore

/// The note on an edit of a scene that a generator builds.
let generatedSceneWarning = "generated scene: a generator will overwrite this edit"

// One handler per request case. A handler throws; `LocalSceneService.run` turns each error into `.failure`.
extension LocalSceneService {
    /// The read requests, and the dispatch of the rest.
    func handle(_ request: ControlRequest, author: EditAuthor) async throws -> ControlResponse {
        switch request {
        case .status:
            return try await status()
        case .findScenes(let query):
            return try await find(query)
        case .getScene(let ref, let detail, let under, let depth, let limit):
            return try await outline(ref, detail: detail, under: under, depth: depth, limit: limit)
        case .getNodes(let ref, let ids):
            return try await nodes(ref, ids: ids)
        case .describeComponents(let types):
            return try describe(types)
        case .history(let ref, let limit):
            return .history(try await store.revisions(of: ref, limit: min(max(limit, 1), 1000)))
        case .render(let ref, let time, let maxEdge):
            return try await render(ref, time: time, maxEdge: maxEdge)
        case .openScene, .getPage, .showPage, .renderPage:
            return try await handlePage(request)
        default:
            return try await handleWrite(request, author: author)
        }
    }

    /// The page requests, and the focus of one frame.
    private func handlePage(_ request: ControlRequest) async throws -> ControlResponse {
        switch request {
        case .openScene(let ref):
            return try await open(ref)
        case .getPage(let key):
            return try await getPage(key)
        case .showPage(let key):
            return try await showPage(key)
        case .renderPage(let key, let maxEdge):
            return try await renderPage(key, maxEdge: maxEdge)
        default:
            throw ControlFailure(code: .badRequest, message: "Not a page request.", fix: "Use a page.* command.")
        }
    }

    /// The requests that change something, and `.subscribe`.
    private func handleWrite(_ request: ControlRequest, author: EditAuthor) async throws -> ControlResponse {
        switch request {
        case .editScene(let ref, let edit, let dryRun):
            return try await applyEdit(ref, edit, dryRun: dryRun, author: author)
        case .createScene(let spec):
            return try await create(spec, author: author)
        case .undo(let ref, let digest, let revision):
            return try await undo(ref, expecting: digest, revision: revision, author: author)
        case .organize(let action):
            return try await organize(action, author: author)
        case .library(let action):
            return try await library(action)
        case .subscribe:
            return .subscribed
        default:
            throw ControlFailure(code: .internalError, message: "The request has no handler.", fix: "Report this message.")
        }
    }

    // MARK: Reads

    private func status() async throws -> ControlResponse {
        let total = try await store.scenes(matching: SceneQuery(limit: 1)).total
        let view = await canvas?.view()
        return .status(StatusReport(appRunning: canvas != nil, openScene: view?.focusedRef, view: view, storePath: storePath, sceneCount: total, catalogVersion: catalog.formatVersion, protocolVersion: ControlProtocol.version))
    }

    /// - Ensures: `limit` is clamped to `1...500` and `offset` to 0 or more (a typed request does not come through the decoder).
    private func find(_ query: SceneQuery) async throws -> ControlResponse {
        var query = query
        query.limit = min(max(query.limit, 1), 500)
        query.offset = max(query.offset, 0)
        let found = try await store.scenes(matching: query)
        return .scenes(found.scenes, total: found.total)
    }

    private func outline(_ ref: SceneRef, detail: OutlineDetail, under: String?, depth: Int?, limit: Int) async throws -> ControlResponse {
        guard (1...2000).contains(limit) else {
            throw ControlFailure(code: .badRequest, message: "limit is \(limit); it must be 1 to 2000.", fix: "Send `limit` from 1 to 2000, and use `under` or `depth` to read one part of a large scene.")
        }
        if let depth, depth < 0 {
            throw ControlFailure(code: .badRequest, message: "depth is \(depth); it must be 0 or more.", fix: "Send `depth` as 0 or more, or leave it out.")
        }
        let stored = try await store.scene(ref)
        if let under, SceneOutliner.node(under, in: stored.document, catalog: catalog) == nil {
            throw ControlFailure(code: .notFound, message: "The scene \(ref) has no node \"\(under)\".", fix: "Call scene.get without `under` to list the node ids of the scene, then send one of them as `under`.")
        }
        return .outline(SceneOutliner.outline(of: stored.document, catalog: catalog, detail: detail, under: under, depth: depth, limit: limit))
    }

    private func nodes(_ ref: SceneRef, ids: [String]) async throws -> ControlResponse {
        let unique = try RequestLimits.uniqueNodeIDs(ids)
        let stored = try await store.scene(ref)
        var found: [NodeDetail] = []
        var missing: [String] = []
        for id in unique {
            if let detail = SceneOutliner.node(id, in: stored.document, catalog: catalog) { found.append(detail) } else { missing.append(id) }
        }
        return .nodes(found, digest: SceneDigest.of(stored.document), missing: missing)
    }

    private func describe(_ types: [String]?) throws -> ControlResponse {
        guard let types, !types.isEmpty else { return .components(catalog) }
        let known = Set(catalog.components.map(\.name))
        let unknown = types.filter { !known.contains($0) }
        guard unknown.isEmpty else {
            throw ControlFailure(code: .badRequest, message: "Unknown component type: \(unknown.joined(separator: ", ")).", fix: "Call components.describe without `types` to list every type. Known types: \(known.sorted().joined(separator: ", ")).")
        }
        let chosen = catalog.components.filter { types.contains($0.name) }
        return .components(ComponentCatalog(formatVersion: catalog.formatVersion, common: catalog.common, components: chosen))
    }

    /// - Throws: `.badRequest` for a `time` that is negative or not finite. `maxEdge` is clamped to `16...4096`.
    private func render(_ ref: SceneRef, time: Double?, maxEdge: Int) async throws -> ControlResponse {
        if let time, !time.isFinite || time < 0 {
            throw ControlFailure(code: .badRequest, message: "time is \(time); it must be 0 or more.", fix: "Send `time` as seconds from 0, or leave it out for the scene default time.")
        }
        let maxEdge = min(max(maxEdge, 16), 4096)
        let stored = try await store.scene(ref)
        let png: Data
        if let canvas, await canvas.view()?.focusedRef == ref {
            png = try await canvas.capture(ref, time: time, maxEdge: maxEdge)
        } else {
            png = try await renderer.png(of: stored, time: time, maxEdge: maxEdge)
        }
        let size = PNGSize.of(png) ?? PNGSize.expected(for: stored.document.canvas, maxEdge: maxEdge)
        return .image(png: png, width: size.width, height: size.height, digest: SceneDigest.of(stored.document))
    }

    /// Focuses the frame of `ref` (`LiveCanvas.focus`): the canvas shows that scene alone and it runs live.
    private func open(_ ref: SceneRef) async throws -> ControlResponse {
        guard let canvas else {
            throw ControlFailure(code: .unavailable, message: "The Lumen app is not running, so no scene can be shown.", fix: "Open the Lumen app, then run scene.open again. Edits work without the app.")
        }
        _ = try await store.summary(ref)
        try await canvas.focus(ref)
        emit(.sceneOpened(ref))
        return .opened(ref)
    }

    // MARK: Writes

    /// Runs `work` as the next turn of `ref` in the gate. Load, commit, canvas and event of one change all happen inside it.
    private func gated(_ ref: SceneRef, _ work: @Sendable () async throws -> ControlResponse) async throws -> ControlResponse {
        let result = await gate.run(ref) { () async -> Result<ControlResponse, ControlFailure> in
            do { return .success(try await work()) } catch { return .failure(ControlFailure.describing(error)) }
        }
        return try result.get()
    }

    private func applyEdit(_ ref: SceneRef, _ edit: SceneEdit, dryRun: Bool, author: EditAuthor) async throws -> ControlResponse {
        guard !edit.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ControlFailure(code: .badRequest, message: "The edit has an empty label.", fix: "Send `label` with a short name for the undo step, such as \"Retitle\".")
        }
        return try await gated(ref) { try await self.applyEditTurn(ref, edit, dryRun: dryRun, author: author) }
    }

    /// When the commit changes the canvas WIDTH or HEIGHT of the scene (the grid of the page changes, see
    /// `SceneDatabase.commit`; another `CanvasSettings` field, such as `fps`, does not), the
    /// page turn is taken inside the scene turn; then `store.page(key)`, `canvas.pageChanged(snapshot)`, and the events
    /// `.sceneChanged` and then `.pageChanged(key:digest:)`. An edit that keeps the canvas size does none of this.
    /// Linked copies (I-APP-LINK-1): an edit of a copy fails with `StoreError.linkedCopy` before any canvas call. An edit of a source
    /// reads its copies before the commit; a resize takes the page turns of their pages too (`copyPageKeys`); after the commit,
    /// `announceCopies` sends one `.sceneChanged` for each changed copy, and the pages of resized copies go in the one `.pageChanged`.
    private func applyEditTurn(_ ref: SceneRef, _ edit: SceneEdit, dryRun: Bool, author: EditAuthor) async throws -> ControlResponse {
        let stored = try await store.scene(ref)
        let outcome = try SceneEditor.apply(edit, to: stored.document, catalog: catalog)
        if dryRun {
            let warnings = Self.warnings(for: stored.summary.origin)
            return .edit(Self.report(ref, outcome, revision: stored.summary.revision, applied: edit.ops.count, persisted: false, live: false, undoable: false, dryRun: true, warnings: warnings))
        }
        if let source = stored.summary.link { throw StoreError.linkedCopy(ref, source: source) }
        let copies = try await store.copies(of: ref)
        let before = Dictionary(copies.map { ($0.ref, $0.digest) }, uniquingKeysWith: { first, _ in first })
        guard outcome.document.canvas.width != stored.document.canvas.width || outcome.document.canvas.height != stored.document.canvas.height else {
            return try await commitEdit(ref, edit, outcome: outcome, stored: stored, pageKey: nil, copies: before, author: author)
        }
        let key = "\(ref.library)/\(stored.summary.categoryID)"
        let keys = [key] + copies.map { "\($0.ref.library)/\($0.categoryID)" }
        return try await inPageTurns(keys) { try await self.commitEdit(ref, edit, outcome: outcome, stored: stored, pageKey: key, copies: before, author: author) }
    }

    /// The commit of an edit, the canvas, and the events. `pageKey` is set when the edit changes the canvas size. `copies` holds the
    /// digest of each linked copy before the commit (I-APP-LINK-1).
    private func commitEdit(_ ref: SceneRef, _ edit: SceneEdit, outcome: EditOutcome, stored: StoredScene, pageKey: String?, copies: [SceneRef: SceneDigest], author: EditAuthor) async throws -> ControlResponse {
        let before = SceneDigest.of(stored.document)
        let summary = try await store.commit(outcome, forward: edit.ops, label: edit.label, author: author, to: ref, expecting: before)
        let live = await show(outcome, base: before, ref: ref, label: edit.label)
        var page: PageSnapshot?
        if let pageKey { page = await announcePage(pageKey) }
        emit(.sceneChanged(ref: ref, digest: outcome.digest, revision: summary.revision, author: author))
        let linked = await announceCopies(of: ref, before: copies, resized: pageKey != nil, author: author)
        emitPageChanged((page.map { [$0] } ?? []) + linked.pages)
        let warnings = Self.warnings(for: stored.summary.origin)
        return .edit(Self.report(ref, outcome, revision: summary.revision, applied: edit.ops.count, persisted: true, live: live, undoable: live, dryRun: false, warnings: warnings))
    }

    private func undo(_ ref: SceneRef, expecting digest: SceneDigest, revision: Int?, author: EditAuthor) async throws -> ControlResponse {
        try await gated(ref) { try await self.undoTurn(ref, expecting: digest, revision: revision, author: author) }
    }

    /// Inside the scene turn, takes the page turn of the page of the scene around the store call (scene turn first, then page).
    /// When the canvas width or height differs before and after (the grid of the page changes, see `SceneDatabase.undo`), reads
    /// the page (`store.page`), calls `canvas.pageChanged(snapshot)`, and emits `.sceneChanged` and then `.pageChanged(key:digest:)`.
    /// An undo or a revert that keeps the canvas size does not announce the page.
    /// Linked copies: as `applyEditTurn` (a copy fails with `StoreError.linkedCopy`; a source announces its changed copies).
    private func undoTurn(_ ref: SceneRef, expecting digest: SceneDigest, revision: Int?, author: EditAuthor) async throws -> ControlResponse {
        let before = try await store.summary(ref)
        if let source = before.link { throw StoreError.linkedCopy(ref, source: source) }
        let key = "\(ref.library)/\(before.categoryID)"
        let copies = try await store.copies(of: ref)
        let copyDigests = Dictionary(copies.map { ($0.ref, $0.digest) }, uniquingKeysWith: { first, _ in first })
        let keys = [key] + copies.map { "\($0.ref.library)/\($0.categoryID)" }
        return try await inPageTurns(keys) {
            let (label, stored) = try await self.stepBack(ref, expecting: digest, revision: revision, author: author)
            let live = await self.show(stored.outcome, base: digest, ref: ref, label: label)
            let opCount = (try? await self.store.revisions(of: ref, limit: 1))?.first?.opCount ?? 0
            let summary = stored.scene.summary
            var page: PageSnapshot?
            let resized = summary.width != before.width || summary.height != before.height
            if resized { page = await self.announcePage(key) }
            self.emit(.sceneChanged(ref: ref, digest: stored.outcome.digest, revision: summary.revision, author: author))
            let linked = await self.announceCopies(of: ref, before: copyDigests, resized: resized, author: author)
            self.emitPageChanged((page.map { [$0] } ?? []) + linked.pages)
            return .edit(Self.report(ref, stored.outcome, revision: summary.revision, applied: opCount, persisted: true, live: live, undoable: live, dryRun: false, warnings: Self.warnings(for: before.origin)))
        }
    }

    /// The store call of an undo or a revert, and the name of the canvas undo step.
    /// - Throws: `.invalid` "Nothing to undo" when the scene is at revision 1 and no `revision` was given; an explicit
    ///   `revision` that does not exist stays `.notFound`.
    private func stepBack(_ ref: SceneRef, expecting digest: SceneDigest, revision: Int?, author: EditAuthor) async throws -> (String, StoredEdit) {
        if let revision {
            return ("Revert to \(revision)", try await store.revert(ref, toRevision: revision, author: author, expecting: digest))
        }
        let newest = try await store.revisions(of: ref, limit: 1).first?.label
        let label = newest.map { "Undo \($0)" } ?? "Undo"
        do {
            return (label, try await store.undo(ref, author: author, expecting: digest))
        } catch StoreError.unknownRevision(_, 1) {
            throw ControlFailure(code: .invalid, message: "Nothing to undo", fix: "The scene is at revision 1, which has no earlier state. Read scene.history for the revisions that exist.")
        }
    }

    /// Shows a stored change on the canvas. The store has committed it already (I-APP-EDIT-4).
    private func show(_ outcome: EditOutcome, base: SceneDigest, ref: SceneRef, label: String) async -> Bool {
        guard let canvas else { return false }
        return await canvas.apply(outcome, base: base, to: ref, label: label)
    }

    private func create(_ spec: CreateScene, author: EditAuthor) async throws -> ControlResponse {
        guard LibraryLoader.isValidID(spec.id) else {
            throw ControlFailure(code: .invalid, message: "\"\(spec.id)\" is not a valid scene id.", fix: "Use lowercase letters, digits and `-`, starting with a letter or a digit.")
        }
        if case .link(let source) = spec.from {
            return try await gated(SceneRef(library: spec.library, scene: spec.id)) { try await self.linkTurn(spec, source: source, author: author) }
        }
        return try await gated(SceneRef(library: spec.library, scene: spec.id)) { try await self.createTurn(spec, author: author) }
    }

    /// Inside the scene turn, takes the page turn (`pageGateKey`); after `store.create` returned, reads the page of the new frame
    /// (`store.page`), calls `canvas.pageChanged(snapshot)`, then emits `.sceneCreated`, then `.pageChanged(key:digest:)`. The new
    /// frame is the last frame of the page; the store holds no place.
    private func createTurn(_ spec: CreateScene, author: EditAuthor) async throws -> ControlResponse {
        var document = try await sourceDocument(spec)
        document.id = spec.id
        var meta = document.meta ?? SceneMeta()
        meta.name = spec.name
        document.meta = meta
        try Self.require(SceneValidator.issues(in: document, catalog: catalog))
        if let ops = spec.ops, !ops.isEmpty {
            let edit = SceneEdit(label: "Create \(spec.id)", expectedDigest: nil, ops: ops)
            document = try SceneEditor.apply(edit, to: document, catalog: catalog).document
        }
        let stored = document
        return try await inPageTurns(["\(spec.library)/\(spec.category)"]) {
            let summary = try await self.store.create(stored, in: spec.library, category: spec.category, origin: .authored, author: author)
            let page = await self.announcePage("\(spec.library)/\(spec.category)")
            self.emit(.sceneCreated(summary))
            self.emitPageChanged(page.map { [$0] } ?? [])
            return .created(summary)
        }
    }

    private func sourceDocument(_ spec: CreateScene) async throws -> SceneDocument {
        switch spec.from {
        case .blank(let width, let height, let kind):
            guard width > 0, height > 0 else {
                throw ControlFailure(code: .invalid, message: "The canvas is \(width)x\(height).", fix: "Send a width and a height above 0.")
            }
            return SceneDocument(id: "new", meta: SceneMeta(kind: kind), canvas: CanvasSettings(width: width, height: height), root: SceneNode(type: "Group", id: "root"))
        case .duplicate(let ref):
            return try await duplicateSource(ref, into: spec.library)
        case .document(let document):
            return document
        case .link:
            throw ControlFailure(code: .internalError, message: "A link reached the create path.", fix: "Report this message.")
        }
    }

    /// The document of `ref` for a copy in library `library`. A source with an asset folder gives the copy `assets.folder`
    /// set to that folder name, so the copy finds the same photos, shapes and fonts (I-APP-LIB-1).
    /// - Throws: `ControlFailure(.badRequest)` when the source has assets and the copy goes to another library.
    private func duplicateSource(_ ref: SceneRef, into library: String) async throws -> SceneDocument {
        let source = try await store.scene(ref)
        var document = source.document
        guard source.assetDirectory != nil else { return document }
        guard ref.library == library else {
            throw ControlFailure(
                code: .badRequest, message: "The scene \(ref) has asset files, and a copy in library \"\(library)\" cannot share them.",
                fix: "Duplicate into library \"\(ref.library)\", or create a blank scene in \"\(library)\" and add the content with scene.edit.")
        }
        document.assets.folder = source.document.assets.folder ?? ref.scene
        return document
    }

    private static func require(_ issues: [SceneIssue]) throws {
        guard issues.isEmpty else {
            throw ControlFailure(code: .invalid, message: "The new scene breaks the scene format (\(issues.count) issue(s)).", fix: "Fix each issue and send the request again.", issues: issues)
        }
    }

    private func organize(_ action: Organize, author: EditAuthor) async throws -> ControlResponse {
        switch action {
        case .move(let ref, let category, let index):
            if let index, index < 0 {
                throw ControlFailure(code: .badRequest, message: "index is \(index); it must be 0 or more.", fix: "Send `index` as 0 or more, or leave it out to put the scene last.")
            }
            return try await gated(ref) { try await self.moveTurn(ref, category: category, index: index, author: author) }
        case .delete(let ref):
            return try await gated(ref) { try await self.deleteTurn(ref) }
        case .unlink(let ref):
            return try await gated(ref) { try await self.unlinkTurn(ref, author: author) }
        }
    }

    /// Inside the scene turn, takes the page turn of each page it changes (the page that lost the frame, then the page that got
    /// it; scene turn first, then page turns in the order of the gate keys). After the store change, reads each snapshot
    /// (`store.page`), calls `canvas.pageChanged` for each, and emits `.sceneChanged`, then `.pageChanged(key:digest:)` for each.
    private func moveTurn(_ ref: SceneRef, category: String, index: Int?, author: EditAuthor) async throws -> ControlResponse {
        let from = "\(ref.library)/\(try await store.summary(ref).categoryID)"
        let to = "\(ref.library)/\(category)"
        let keys = from == to ? [from] : [from, to]
        return try await inPageTurns(keys) {
            try await self.store.move(ref, toCategory: category, index: index)
            let summary = try await self.store.summary(ref)
            var pages: [PageSnapshot] = []
            for key in keys { if let page = await self.announcePage(key) { pages.append(page) } }
            self.emit(.sceneChanged(ref: ref, digest: summary.digest, revision: summary.revision, author: author))
            self.emitPageChanged(pages)
            return .organized
        }
    }

    /// The canvas hears of the delete after the store did, so it never shows a scene that the store lost. In the page turn of the
    /// page of the scene: `store.delete`, `store.page`, `canvas.closed`, `canvas.pageChanged`, then `.sceneDeleted`, then `.pageChanged`.
    private func deleteTurn(_ ref: SceneRef) async throws -> ControlResponse {
        let key = "\(ref.library)/\(try await store.summary(ref).categoryID)"
        return try await inPageTurns([key]) {
            try await self.store.delete(ref)
            let page = try? await self.store.page(key)
            await self.canvas?.closed(ref)
            if let page { await self.canvas?.pageChanged(page) }
            self.emit(.sceneDeleted(ref))
            self.emitPageChanged(page.map { [$0] } ?? [])
            return .organized
        }
    }

    /// An `.importFolder` that created scenes changes pages; see `importTurn` for the page turns.
    private func library(_ action: LibraryAction) async throws -> ControlResponse {
        switch action {
        case .importFolder(let path, let generated):
            return .library(try await importPath(try Self.folder(path), generated: generated))
        case .export(let id, let path, let canonical):
            return .library(.exported(try await store.exportLibrary(id, to: try Self.folder(path), canonical: canonical)))
        case .drift(let id, let path):
            return .library(.drift(try await store.drift(of: id, against: try Self.folder(path))))
        case .status:
            return .library(.status(try await store.libraries(), folders: try await store.folders()))
        case .folderSet, .folderDelete, .folderExport, .create, .organize:
            return .library(try await structure(action))
        }
    }

    /// The folder of a library request. The decoder makes the path absolute in the client process; a relative path
    /// here would mean the current folder of THIS process (the app), which the caller did not mean.
    static func folder(_ path: String) throws -> URL {
        guard path.hasPrefix("/") else {
            throw ControlFailure(code: .badRequest, message: "The path \"\(path)\" is not absolute.", fix: "Send an absolute path that starts with `/`.")
        }
        return URL(fileURLWithPath: path)
    }

    // MARK: Reports and events

    static func warnings(for origin: SceneOrigin) -> [String] {
        if case .generated = origin { return [generatedSceneWarning] }
        return []
    }

    private static func report(_ ref: SceneRef, _ outcome: EditOutcome, revision: Int, applied: Int, persisted: Bool, live: Bool, undoable: Bool, dryRun: Bool, warnings: [String]) -> EditReport {
        EditReport(ref: ref, digest: outcome.digest, revision: revision, applied: applied, changedNodes: outcome.changedNodes, impact: outcome.impact,
                   persisted: persisted, live: live, undoable: undoable, dryRun: dryRun, warnings: warnings)
    }

    /// Sends `event` to every open stream.
    func emit(_ event: ControlEvent) {
        let open = subscribers.withLock { Array($0.values) }
        for continuation in open { continuation.yield(event) }
    }
}

/// The pixel size of a PNG from its header.
enum PNGSize {
    /// The size in the IHDR chunk, or nil when `data` is not a PNG.
    static func of(_ data: Data) -> (width: Int, height: Int)? {
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let bytes = [UInt8](data.prefix(24))
        guard bytes.count == 24, Array(bytes[0..<8]) == signature else { return nil }
        func word(_ at: Int) -> Int { bytes[at...(at + 3)].reduce(0) { $0 << 8 | Int($1) } }
        return (word(16), word(20))
    }

    /// The size that `SceneRendering.png` promises: the longer edge is `min(maxEdge, canvas long edge)`.
    static func expected(for canvas: CanvasSettings, maxEdge: Int) -> (width: Int, height: Int) {
        let long = max(canvas.width, canvas.height)
        guard long > 0 else { return (0, 0) }
        let scale = min(1, Double(maxEdge) / Double(long))
        return (max(1, Int((Double(canvas.width) * scale).rounded())), max(1, Int((Double(canvas.height) * scale).rounded())))
    }
}
