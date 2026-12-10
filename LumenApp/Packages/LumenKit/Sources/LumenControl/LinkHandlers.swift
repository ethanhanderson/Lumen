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
        if let ops = spec.ops, !ops.isEmpty {
            throw ControlFailure(code: .badRequest, message: "A linked copy takes no `ops`: it always shows its source.", fix: "Leave out `ops`, and edit the source \(source) instead.")
        }
        let key = "\(spec.library)/\(spec.category)"
        return try await inPageTurns([key]) {
            let summary = try await self.store.createLink(to: source, id: spec.id, name: spec.name, in: spec.library, category: spec.category, author: author)
            let page = await self.announcePage(key)
            self.emit(.sceneCreated(summary))
            self.emitPageChanged(page.map { [$0] } ?? [])
            return .created(summary)
        }
    }

    /// `scene.organize` with `action: unlink`, inside the scene turn of `ref`.
    /// - Ensures: `store.unlink(ref)`, then `.sceneChanged(ref:digest:revision:author:)` with the unchanged digest and revision, so the
    ///   app reads the summary again and drops the mark; then `announcePage` of its page and `.pageChanged` (the frame lost its link).
    ///   Answers `.organized`. An unlink of a scene that is not a copy answers `.organized` and changes nothing.
    func unlinkTurn(_ ref: SceneRef, author: EditAuthor) async throws -> ControlResponse {
        let key = "\(ref.library)/\(try await store.summary(ref).categoryID)"
        return try await inPageTurns([key]) {
            let before = try await self.store.summary(ref)
            guard before.link != nil else { return .organized }
            let summary = try await self.store.unlink(ref)
            let page = await self.announcePage(key)
            self.emit(.sceneChanged(ref: ref, digest: summary.digest, revision: summary.revision, author: author))
            self.emitPageChanged(page.map { [$0] } ?? [])
            return .organized
        }
    }

    /// The pages that the copies of `source` are on, as page keys, for the page turns of a write that may resize them.
    /// - Ensures: unique keys, in the order of the copies; empty when `source` has no copy.
    func copyPageKeys(of source: SceneRef) async throws -> [String] {
        var keys: [String] = []
        for copy in try await store.copies(of: source) {
            let key = "\(copy.ref.library)/\(copy.categoryID)"
            if !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    /// After a source write (edit, undo, revert) that the store committed: tells the canvas and the subscribers which copies changed.
    /// - Requires: the caller holds the scene turn of `source`, and the page turns of `copyPageKeys(of:)` when the write resized it.
    /// - Requires: `before` maps each copy ref to its digest before the write (from `store.copies(of:)` read before it).
    /// - Ensures: for each copy whose digest changed: `.sceneChanged(ref: copy, digest:, revision:, author:)`; no `LiveCanvas.apply`
    ///   (the app reads a changed copy from the event, and a copy gets no undo step or agent notice). When `resized` is true, each page
    ///   of a changed copy is read and announced (`announcePage`) and returned for one `.pageChanged` with the page of the source.
    /// - Ensures: returns the changed copies, by ref.
    func announceCopies(of source: SceneRef, before: [SceneRef: SceneDigest], resized: Bool, author: EditAuthor) async -> (copies: [SceneRef], pages: [PageSnapshot]) {
        guard !before.isEmpty, let after = try? await store.copies(of: source) else { return ([], []) }
        var changed: [SceneRef] = []
        var keys: [String] = []
        for copy in after where before[copy.ref] != nil && before[copy.ref] != copy.digest {
            changed.append(copy.ref)
            emit(.sceneChanged(ref: copy.ref, digest: copy.digest, revision: copy.revision, author: author))
            let key = "\(copy.ref.library)/\(copy.categoryID)"
            if resized, !keys.contains(key) { keys.append(key) }
        }
        var pages: [PageSnapshot] = []
        for key in keys { if let page = await announcePage(key) { pages.append(page) } }
        return (changed, pages)
    }
}
