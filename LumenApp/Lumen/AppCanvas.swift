import Foundation
import LumenComponents
import LumenControl
import LumenEdit
import LumenStore

/// The open canvas of the app as the control service sees it (`LiveCanvas`). Every call hops to the main actor, where the
/// model and the libraries live. The service calls it only after the store holds the change (I-APP-EDIT-4).
final class AppCanvas: LiveCanvas {
    /// The model does not own this canvas: the model owns the host, the host owns the service, the service owns this.
    private weak let model: AppModel?
    /// Reads the revision that a change created (the host is `Sendable`; the read runs off the main thread).
    private let host: SceneHost

    init(model: AppModel, host: SceneHost) {
        self.model = model
        self.host = host
    }

    /// What the canvas shows: the page, or the focused frame. nil while a scene from a file is shown (it has no page).
    func view() async -> CanvasView? {
        await MainActor.run {
            guard let model, !model.isFileSceneOpen else { return nil }
            return model.pageModel?.view
        }
    }

    /// Shows a page with every frame fitted (`LiveCanvas.show(page:)`).
    /// - Ensures: on the main actor it calls `PageModel.show(page:)`, which reads the page off the main actor and then fits it (`PageModel.refit()`), placing the frames in the grid first.
    /// - Throws: `ControlFailure(.notFound)` when the store has no page `key`; it checks that before it calls the model.
    func show(page key: String) async throws {
        do {
            _ = try await host.database.page(key)
        } catch {
            throw ControlFailure(
                code: .notFound, message: "The Lumen app has no page \(key).",
                fix: "List the pages with page.get (no key), then run page.show with one of their keys.")
        }
        await model?.showPage(key)
    }

    /// A page changed in the store (`LiveCanvas.pageChanged(_:)`).
    /// - Ensures: on the main actor it calls `PageModel.apply(_:)`, which lays the frames out again in the grid (`PageModel.layout`), fits the page, and marks only the changed frames for a render.
    ///   It does nothing when `page` is not the shown page. When the focused scene is no longer on the page (moved or deleted), the
    ///   canvas leaves the focus and shows the page (`PageModel.apply`).
    func pageChanged(_ page: PageSnapshot) async {
        await MainActor.run {
            guard let model, let pages = model.pageModel else { return }
            let wasFocused = pages.focusedSceneID
            pages.apply(page)
            if wasFocused != nil, pages.focusedSceneID == nil { model.hideEditor() }
        }
    }

    func focus(_ ref: SceneRef) async throws {
        let shown = await model?.focusFrame(ref) ?? false
        guard shown else {
            throw ControlFailure(
                code: .notFound, message: "The Lumen app has no scene \(ref).",
                fix: "List the scenes with scene.find, then run scene.open with one of their refs.")
        }
    }

    func apply(_ outcome: EditOutcome, base: SceneDigest, to ref: SceneRef, label: String) async -> Bool {
        // The store committed and the gate holds the scene, so this is the revision of `outcome`.
        let revision = try? await host.summary(ref).revision
        return await MainActor.run { model?.applyStored(outcome, ref: ref, label: label, revision: revision) ?? false }
    }

    /// A folder, a library or a page changed in the store (`LiveCanvas.librariesChanged`). The libraries and the design index read again, and the
    /// canvas shows the first readable page when the shown page is gone.
    func librariesChanged() async {
        await model?.reloadLibrariesNow()
    }

    func closed(_ ref: SceneRef) async {
        await MainActor.run { model?.storeClosed(ref) }
    }

    func capture(_ ref: SceneRef, time: Double?, maxEdge: Int) async throws -> Data {
        let shown = await MainActor.run { model?.captureState(for: ref) }
        guard let shown else {
            throw ControlFailure(
                code: .unavailable, message: "The scene \(ref) is not open in the Lumen app.",
                fix: "Open it with scene.open, then run scene.render again.")
        }
        return try await AppSceneRenderer().png(document: shown.document, assetDirectory: shown.assetDirectory, time: time, maxEdge: maxEdge)
    }
}
