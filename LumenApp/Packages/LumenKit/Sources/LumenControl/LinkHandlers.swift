import Foundation
import LumenComponents
import LumenEdit
import LumenStore

// The control side of linked copies (I-APP-LINK-1). The store syncs the copies of a source inside the write of the source; this
// file tells the canvas and the subscribers which copies changed. A copy changes only through its source, so it takes no scene
// turn of its own here: the turn of the source orders it (a copy takes no edit, undo or revert, `StoreError.linkedCopy`).

extension LocalSceneService {
    /// `scene.create` with `from: {"link": source}`, inside the scene turn of the new ref.
    /// - Requires: `spec.ops` is nil or empty (a copy takes no edit of its own); else `ControlFailure(.badRequest)` and nothing changes.
    /// - Ensures: in the page turn of `spec.library/spec.category`: `store.createLink`, then `announcePage`, then `.sceneCreated`, then
    ///   `.pageChanged`, as `createTurn` does. Answers `.created(summary)` with `summary.link == source`.
    /// - Ensures: `spec.id` is checked with `LibraryLoader.isValidID` before (by `create`).
    func linkTurn(_ spec: CreateScene, source: SceneRef, author: EditAuthor) async throws -> ControlResponse {
        fatalError("not implemented")
    }

    /// `scene.organize` with `action: unlink`, inside the scene turn of `ref`.
    /// - Ensures: `store.unlink(ref)`, then `.sceneChanged(ref:digest:revision:author:)` with the unchanged digest and revision, so the
    ///   app reads the summary again and drops the mark; then `announcePage` of its page and `.pageChanged` (the frame lost its link).
    ///   Answers `.organized`. An unlink of a scene that is not a copy answers `.organized` and changes nothing.
    func unlinkTurn(_ ref: SceneRef, author: EditAuthor) async throws -> ControlResponse {
        fatalError("not implemented")
    }

    /// The pages that the copies of `source` are on, as page keys, for the page turns of a write that may resize them.
    /// - Ensures: unique keys, in the order of the copies; empty when `source` has no copy.
    func copyPageKeys(of source: SceneRef) async throws -> [String] {
        fatalError("not implemented")
    }

    /// After a source write (edit, undo, revert) that the store committed: tells the canvas and the subscribers which copies changed.
    /// - Requires: the caller holds the scene turn of `source`, and the page turns of `copyPageKeys(of:)` when the write resized it.
    /// - Requires: `before` maps each copy ref to its digest before the write (from `store.copies(of:)` read before it).
    /// - Ensures: for each copy whose digest changed: `.sceneChanged(ref: copy, digest:, revision:, author:)`; no `LiveCanvas.apply`
    ///   (the app reads a changed copy from the event, and a copy gets no undo step or agent notice). When `resized` is true, each page
    ///   of a changed copy is read and announced (`announcePage`) and returned for one `.pageChanged` with the page of the source.
    /// - Ensures: returns the changed copies, by ref.
    func announceCopies(of source: SceneRef, before: [SceneRef: SceneDigest], resized: Bool, author: EditAuthor) async -> (copies: [SceneRef], pages: [PageSnapshot]) {
        fatalError("not implemented")
    }
}
