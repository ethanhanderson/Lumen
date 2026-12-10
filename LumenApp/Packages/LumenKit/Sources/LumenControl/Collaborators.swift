import Foundation
import LumenComponents
import LumenEdit
import LumenStore

/// The store as the control service sees it. `SceneDatabase` conforms (the parent connects them), and a test
/// can pass a small conformer. `LumenControl` never names the concrete store.
/// Every method throws `StoreError` (I-APP-DB-1: only `Sendable` snapshots leave the store).
public protocol SceneStoring: Sendable {
    func libraries() async throws -> [LibrarySummary]
    func categories(in library: String) async throws -> [CategorySummary]
    /// - Ensures: `total` counts every match; `scenes` is cut at `query.limit` from `query.offset`.
    func scenes(matching query: SceneQuery) async throws -> (scenes: [SceneSummary], total: Int)
    func scene(_ ref: SceneRef) async throws -> StoredScene
    func summary(_ ref: SceneRef) async throws -> SceneSummary
    /// - Ensures: newest revision first, at most `limit`.
    func revisions(of ref: SceneRef, limit: Int) async throws -> [RevisionSummary]
    /// Stores one applied edit as one revision.
    /// - Requires: `outcome.document` came from `SceneEditor.apply` on the scene whose digest is `expecting`.
    /// - Ensures: the change is saved before this returns; revision rises by 1; `forward` and
    ///   `outcome.inverse` are stored so `undo` works; the summary columns are recomputed from the document.
    /// - Throws: `StoreError.conflict` when the stored digest is not `expecting`; nothing changes.
    func commit(_ outcome: EditOutcome, forward: [SceneOp], label: String, author: EditAuthor, to ref: SceneRef, expecting digest: SceneDigest) async throws -> SceneSummary
    /// - Throws: `StoreError.duplicate`, `.unknownLibrary`, `.unknownCategory`, `.invalid`.
    func create(_ document: SceneDocument, in library: String, category: String, origin: SceneOrigin, author: EditAuthor) async throws -> SceneSummary
    func delete(_ ref: SceneRef) async throws
    /// Adds a linked copy of `source` (I-APP-LINK-1).
    /// - Ensures: as `SceneDatabase.createLink`.
    /// - Throws: `StoreError.notFound(source)`, `.duplicate`, `.badLink`, `.unknownLibrary`, `.unknownCategory`, `.invalid`.
    func createLink(to source: SceneRef, id: String, name: String, in library: String, category: String, author: EditAuthor) async throws -> SceneSummary
    /// Ends the link of a copy; a scene that is not a copy is returned unchanged. - Ensures: as `SceneDatabase.unlink`.
    func unlink(_ ref: SceneRef) async throws -> SceneSummary
    /// The linked copies of `source`, by ref (empty when none).
    func copies(of source: SceneRef) async throws -> [SceneSummary]
    /// - Requires: `index` is nil (last) or `>= 0`.
    func move(_ ref: SceneRef, toCategory category: String, index: Int?) async throws
    /// Reverses the newest revision as a new revision.
    /// - Ensures: as `SceneDatabase.undo`: the stored change is returned as a `StoredEdit` (scene and outcome).
    /// - Throws: `StoreError.conflict` when the stored digest is not `expecting`; nothing changes.
    func undo(_ ref: SceneRef, author: EditAuthor, expecting: SceneDigest) async throws -> StoredEdit
    /// Makes the scene equal to revision `revision`, as a new revision.
    /// - Throws: `StoreError.unknownRevision`; `StoreError.conflict` when the stored digest is not `expecting`.
    func revert(_ ref: SceneRef, toRevision revision: Int, author: EditAuthor, expecting: SceneDigest) async throws -> StoredEdit
    /// - Parameter generatedScenes: scene id -> generator name; the import marks those scenes `.generated(by:)`.
    /// - Ensures: as `SceneDatabase.importLibrary`: a store edit is never overwritten; a file that changed on both sides is
    ///   listed in `ImportReport.conflicts`.
    func importLibrary(from folder: URL, author: EditAuthor, generatedScenes: [String: String]) async throws -> ImportReport
    /// - Returns: the paths written, relative to `folder`.
    /// - Parameter canonical: write every scene with the canonical encoder; changes no store row (a verification export).
    func exportLibrary(_ id: String, to folder: URL, canonical: Bool) async throws -> [String]
    func drift(of library: String, against folder: URL) async throws -> [LibraryDrift]
    /// One page: a category with its frames (I-APP-PAGE-1). The rectangles are the automatic grid at `PageLayout.defaultAspect`.
    /// - Parameter key: `<library id>/<category id>`.
    /// - Ensures: `PageSnapshot.digest` is `PageDigest.of(frames)`; frames are in scene order.
    /// - Throws: `StoreError.unknownLibrary`, `.unknownCategory` for a key that names none.
    func page(_ key: String) async throws -> PageSnapshot
    /// Every page of `library`, in category order.
    /// - Throws: `StoreError.unknownLibrary`.
    func pages(in library: String) async throws -> [PageSnapshot]

    // MARK: Folders of design files and the libraries in them (I-APP-DB-4)

    /// - Ensures: every folder, by order then id, with its library count.
    func folders() async throws -> [FolderSummary]
    /// - Throws: `StoreError.invalidID`.
    func upsertFolder(_ manifest: FolderManifest) async throws
    /// - Throws: `StoreError.unknownFolder`; `.folderInUse` when a library still names the folder (nothing changes).
    func deleteFolder(_ id: String) async throws
    /// Creates an empty library whose files will live in `directory`; the place (`seed`, `user`, `external`) comes from the directory.
    /// - Throws: `StoreError.invalidID`, `.libraryExists`, `.unknownFolder`.
    func createLibrary(_ manifest: LibraryManifest, folder: String?, at directory: URL) async throws -> LibrarySummary
    /// - Throws: `StoreError.unknownLibrary`, `.unknownFolder`.
    func setFolder(ofLibrary id: String, to folder: String?) async throws
    /// Moves a page with all its scenes to another library, as `SceneDatabase.movePage`.
    /// - Throws: `StoreError.unknownCategory`, `.unknownLibrary`, `.pageExists`, `.duplicate`; nothing changes then.
    func movePage(_ key: String, toLibrary target: String, index: Int?) async throws -> [SceneMove]
    /// - Returns: the refs of the removed scenes. Throws `StoreError.unknownCategory`.
    func deletePage(_ key: String) async throws -> [SceneRef]
    /// - Throws: `StoreError.unknownLibrary`; `.libraryNotEmpty` while the library has a category (nothing changes).
    func deleteLibrary(_ id: String) async throws
    /// Reads the `folder.json` of a folder directory (not its libraries). Returns `["folder.json"]` for a conflict, else `[]`.
    func importFolder(from directory: URL) async throws -> [String]
    /// Writes `folder.json` to `directory`; returns the paths written.
    func exportFolder(_ id: String, to directory: URL) async throws -> [String]
}

/// The canvas of the running app. The app implements it; "no app" is `nil` where a service takes one.
/// A library is a design file, a category is a page, a scene is a frame on its page (an automatic grid). The canvas shows one page with
/// every frame visible, or one frame focused (a focused frame runs live).
public protocol LiveCanvas: Sendable {
    /// What the canvas shows now: nil when the app shows a scene from a file.
    func view() async -> CanvasView?
    /// Shows a page with every frame fitted in the view.
    /// - Throws: `ControlFailure(.notFound)` when the app has no such page.
    func show(page key: String) async throws
    /// Focuses one frame: the canvas shows that scene alone and it runs live. (This replaces `show(_ ref:)`.)
    /// - Throws: `ControlFailure(.notFound)` when the app has no such scene.
    func focus(_ ref: SceneRef) async throws
    /// Shows a stored change on the canvas. The store has committed `outcome` already (I-APP-EDIT-4).
    /// - Parameter base: the digest of the scene that the store held before the change.
    /// - Ensures: returns true when the canvas now holds `outcome.document` for that frame and a render of that frame is queued
    ///   or done (the page of `ref` is the shown page, the frame focused or not). It renders ONLY that frame again, and
    ///   registers ONE undo step named `label`, whose action is `SceneService.run(.undo)`. `EditReport.live` is this value.
    /// - Ensures: when the canvas document has another digest than `base` (the canvas missed a change), it reloads the scene
    ///   from the store and shows `outcome.digest`.
    /// - Ensures: returns false when the page of `ref` is not shown (or, as a bug of the app, when the reload from the store
    ///   fails). It never returns true for a state that the store does not hold.
    func apply(_ outcome: EditOutcome, base: SceneDigest, to ref: SceneRef, label: String) async -> Bool
    /// The scene list of a page, or the size of one of its frames, changed in the store (create, move, delete, a canvas size
    /// change, an import). The store has committed the change already (I-APP-EDIT-4). The service calls it with the snapshot that it read
    /// after the change, in commit order, inside the page gate turn.
    /// - Ensures: when that page is shown, the canvas shows the new frames; no frame that did not change is rendered again.
    ///   When another page is shown, it does nothing.
    /// - Ensures: when the focused scene is no longer on that page (moved or deleted), the canvas leaves the focus and shows
    ///   the page.
    func pageChanged(_ page: PageSnapshot) async
    /// Tells the canvas that the store deleted `ref`.
    /// - Ensures: a canvas that shows `ref` focused stops showing it alone (it shows its page), so `view()` is no longer
    ///   `.focused` on `ref`. It does nothing for another scene. The service calls it after `SceneStoring.delete` returned.
    func closed(_ ref: SceneRef) async
    /// The design files changed in the store: a folder or a library was created, changed, put in a folder or deleted, a page moved to
    /// another library or was deleted, or an import added any of them. The store has committed the change already (I-APP-EDIT-4); the
    /// service calls it after `closed(_:)` for each scene that left its address, and after `pageChanged` for the page that arrived.
    /// - Ensures: the canvas reads the folders, libraries and pages again from the store. When the page or the focused scene that it
    ///   shows is gone (its address changed or it was deleted), it shows the first page that exists. A frame whose scene and size did
    ///   not change is not rendered again.
    func librariesChanged() async
    /// A PNG of one frame of the live canvas.
    /// - Requires: `maxEdge` in `16...4096`.
    /// - Throws: `ControlFailure(.unavailable)` when `ref` is not focused.
    func capture(_ ref: SceneRef, time: Double?, maxEdge: Int) async throws -> Data
}

/// The offscreen renderer for a closed app (`OfflineRenderer` in the `lumen` target, with LumenExport).
public protocol SceneRendering: Sendable {
    /// - Requires: `maxEdge` in `16...4096`.
    /// - Ensures: a PNG whose longer edge is `min(maxEdge, canvas long edge)`; `time == nil` means the scene default time.
    func png(of scene: StoredScene, time: Double?, maxEdge: Int) async throws -> Data
    /// A picture of a whole page: every frame in the automatic grid at `PageLayout.defaultAspect` on a neutral background, the page bounds fitted to `maxEdge`.
    /// - Requires: `maxEdge` in `16...4096`; `scenes` holds the stored scene of each frame of `page`, in any order.
    /// - Ensures: a PNG whose longer edge is `min(maxEdge, bounds long edge)`.
    /// - Throws: `ControlFailure` only: `.invalid` for a page with no frame.
    func png(ofPage page: PageSnapshot, scenes: [StoredScene], maxEdge: Int) async throws -> Data
}
