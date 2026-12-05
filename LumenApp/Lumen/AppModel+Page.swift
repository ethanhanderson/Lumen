import AppKit
import Foundation
import LumenComponents
import LumenEdit
import LumenEngine
import LumenStore

/// The page canvas as the app model drives it: the first view of a launch, a page change, the focus on one frame (which shows the
/// live editor over the canvas), and the way back. `PageModel` keeps the values; this extension keeps the window state.
extension AppModel: PageSceneProviding {
    // MARK: Pages

    /// The scene JSON and asset folder of a frame, from the libraries in memory (no store read).
    func pageSource(_ ref: SceneRef) -> PageSceneSource? {
        libraries.scene(ref: ref).map { PageSceneSource(json: $0.encoded, assetDirectory: $0.assetDirectory) }
    }

    /// The first view of a launch: the page (or the focused frame) that `LaunchPipeline` read off the main thread. Without a store
    /// there are no pages, and the first scene of the first library opens in the editor as before.
    func openFirstView() async {
        guard let host else {
            if let scene = libraries.allCategories.first?.scenes.first {
                openLibrary(scene)
                showsEditor = true
            }
            return
        }
        let model = PageModel(host: host)
        model.onViewSizeChange = { [weak self] in self?.canvasSizeChanged() }
        pageModel = model
        guard let launch = LaunchPipeline.takeLaunchPage() else {
            await showFirstReadablePage(model)
            return
        }
        model.adopt(view: launch.view, snapshot: launch.snapshot)
        if case .focused(_, let sceneID) = launch.view, let scene = libraries.scene(ref: SceneRef(library: launch.snapshot.category.libraryID, scene: sceneID)) {
            // A focused launch shows the live editor at once. The page canvas mounts after its first live frame (`editorIsLive`)
            // and fills the page in the background, so Back shows pictures at once.
            openLibrary(scene)
            showsEditor = true
            return
        }
        launchedInPageView = true
        pageCanvasMounted = true
    }

    /// The launch could not read its page (the store opened, but the page is not readable): the first readable page shows, and one
    /// message says which page failed.
    private func showFirstReadablePage(_ model: PageModel) async {
        let all = libraries.allCategories.map(\.id)
        var keys: [String] = []
        let stored = PageModel.storedView().flatMap { LibraryStore.currentPageKey($0.page, in: libraries.libraries) }
        for key in [stored, "ncbf-live/live"].compactMap({ $0 }) + all where all.contains(key) && !keys.contains(key) {
            keys.append(key)
        }
        guard !keys.isEmpty else { return }
        launchedInPageView = true
        pageCanvasMounted = true
        let result = await model.showFirstReadable(of: keys)
        guard let failed = result.failed.first else { return }
        let failedName = libraries.category(id: failed)?.name ?? failed
        guard let shown = result.shown else {
            launchedInPageView = false
            errorMessage = "The page \(failedName) cannot be read from the scene store."
            return
        }
        errorMessage = "The page \(failedName) cannot be read, so Lumen shows \(libraries.category(id: shown)?.name ?? shown) instead."
    }

    /// Shows a page with every frame fitted (the page picker, the page shortcuts, `page.show`).
    /// - Ensures: returns true when this request showed the page. A request that a newer one replaced while the page was read returns
    ///   false and changes nothing.
    @discardableResult
    func showPage(_ key: String) async -> Bool {
        guard let pageModel else { return false }
        // A notice names a frame of the page that was shown. Another page does not carry it over.
        let isOtherPage = key != category
        if isOtherPage {
            if notice != nil { clearNotice() }
            pendingDelete = nil
        }
        pageShowToken += 1
        let token = pageShowToken
        if showsEditor { hideEditor() }
        pageCanvasMounted = true
        let shown = await pageModel.show(page: key)
        // The undo steps of scene edits go with the page: an undo never changes a
        // scene that the user cannot see. Focusing a frame of the same page, or coming back from it, does not remove them.
        if shown, isOtherPage {
            undoTokens.removeAllSteps(from: undoManager)
            topStoreStep = nil
        }
        return shown && token == pageShowToken
    }

    /// Focuses one frame: the canvas zooms to it, then the live editor shows that scene alone (`scene.open`, double click, Return).
    /// Returns false when the store has no such scene.
    func focusFrame(_ ref: SceneRef) async -> Bool {
        guard let scene = await knownScene(ref) else { return false }
        guard let pageModel else {
            openLibrary(scene)
            showsEditor = true
            return true
        }
        guard await showPageOf(ref, scene: scene, model: pageModel) else { return false }
        if showsEditor, pageModel.focusedSceneID == ref.scene { return true }
        await zoomInto(ref, scene: scene, model: pageModel)
        return true
    }

    /// Shows the page of `scene` when the canvas shows another one. Returns false when the frame is not on that page.
    private func showPageOf(_ ref: SceneRef, scene: LibraryScene, model: PageModel) async -> Bool {
        let key = "\(scene.libraryID)/\(scene.categoryID)"
        if model.view?.page != key || model.frame(for: ref) == nil {
            await showPage(key)
        }
        return model.frame(for: ref) != nil
    }

    /// The canvas zooms to the frame, then the live editor shows the scene.
    private func zoomInto(_ ref: SceneRef, scene: LibraryScene, model: PageModel) async {
        if showsEditor || model.focusedSceneID != nil { leaveFocus() }
        pageCanvasMounted = true
        model.focus(ref)
        // The scene starts to load now, while the canvas zooms to it. The editor is not on screen yet.
        openLibrary(scene)
        if let target = model.viewport(fitting: ref, padding: 0) {
            await model.animateViewport(to: target)
        }
        guard model.focusedSceneID == ref.scene else { return }
        showsEditor = true
    }

    /// The scene `ref` from the libraries, or from the store when the libraries do not have it yet.
    private func knownScene(_ ref: SceneRef) async -> LibraryScene? {
        if let scene = libraries.scene(ref: ref) { return scene }
        guard let loaded = try? await host?.libraryScene(ref) else { return nil }
        libraries.insert(loaded, at: nil)
        pageModel?.sourcesChanged()
        return libraries.scene(ref: ref)
    }

    /// Back, Escape: the live editor goes, the canvas shows the page again, and the frame's picture shows the latest document.
    func leaveFocus() {
        guard showsEditor || pageModel?.focusedSceneID != nil else { return }
        hideEditor()
        pageCanvasMounted = true
        pageModel?.leaveFocus()
    }

    /// Sends the edit that waits and hides the live editor. The page canvas draws again.
    func hideEditor() {
        flushCommit()
        showsEditor = false
        focusLiveReady = false
        pageModel?.isCovered = false
        // Back and Escape: the canvas takes the keys again.
        pageModel?.requestKeyboardFocus()
    }

    /// A scene from a file opened in the editor: it has no frame, so the editor shows at once.
    func showFileScene() {
        pageModel?.leaveFocus()
        focusLiveReady = false
        pageModel?.isCovered = false
        showsEditor = true
    }

    /// The live editor drew its first frame of the open scene.
    func editorIsLive() {
        guard !focusLiveReady else { return }
        focusLiveReady = true
        pageModel?.isCovered = showsEditor
        // A focused launch mounts the page canvas now, after its first live frame. The canvas draws nothing under the editor, but
        // it fills the frames of the page once in the background, so Back shows pictures at once.
        pageCanvasMounted = true
        loadListsAfterLaunch()
    }

    // MARK: Launch marks and sizes

    /// The page canvas presented its first picture. The render thread marked the launch already (`PageCanvasView.endsLaunch`).
    func pageFirstFrame() {
        launchedInPageView = false
        recordCanvasSize()
        loadListsAfterLaunch()
    }

    /// The canvas changed size: the size is saved 0.5 s after the last change, so the next launch pre-renders at the right size.
    func canvasSizeChanged() {
        canvasSizeTask?.cancel()
        canvasSizeTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            recordCanvasSize()
        }
    }

    /// Saves the size of the page canvas (points and scale) for the next launch, which plans the frames with it.
    func recordCanvasSize() {
        guard let pageModel, pageModel.viewSize.width > 0 else { return }
        UserDefaults.standard.set("\(pageModel.viewSize.width),\(pageModel.viewSize.height),\(pageModel.backingScale)", forKey: LaunchSizes.canvasKey)
    }

    /// The stage of the live editor has a size. It is the pixel size that the next focused launch warms its renderer at.
    func stageChanged(area: CGSize, scale: Double, canvas: CGSize) {
        guard area.width > 0, area.height > 0 else { return }
        stageArea = area
        stageScale = scale
        let size = CanvasFit.pixelSize(canvas: canvas, in: area, scale: scale)
        UserDefaults.standard.set("\(size.width)x\(size.height)", forKey: LaunchSizes.stageKey)
    }

    /// The canvas size in pixels that a library scene gets in the editor.
    func canvasPixelSize(for scene: LibraryScene) -> LumenEngine.RenderSize? {
        let area = stageArea.width > 0 ? stageArea : (pageModel?.viewSize ?? .zero)
        let scale = stageArea.width > 0 ? stageScale : (pageModel?.backingScale ?? 2)
        guard area.width > 0, area.height > 0 else { return nil }
        return CanvasFit.pixelSize(canvas: CGSize(width: scene.document.canvas.width, height: scene.document.canvas.height), in: area, scale: scale)
    }

    // MARK: Export

    /// True when Export has a scene: the open one in the editor, or the selected frame (not while a frame zooms into focus).
    var canExport: Bool {
        showsEditor || selectedFrame != nil
    }

    /// Export of the focused scene, or of the selected frame (it opens in the model first, with no editor on screen).
    func exportFrame(custom: Bool) {
        if !showsEditor, let ref = selectedFrame, let scene = libraries.scene(ref: ref) {
            openLibrary(scene)
        }
        if custom { openExport() } else { exportSelectedScene() }
    }
}

/// What a launch remembers about sizes, beside the stored view (`PageModel.storedView()`): the size of the page canvas and the pixel
/// size of the stage of the live editor. It replaces `LastSession`.
enum LaunchSizes {
    static let canvasKey = "canvas.size"
    static let stageKey = "canvas.stage"

    /// The size of the page canvas of the last launch in points, and its pixel scale. nil when none is stored. Reads `UserDefaults` only.
    static func canvas() -> (size: CGSize, scale: Double)? {
        guard let text = UserDefaults.standard.string(forKey: canvasKey) else { return nil }
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 3, parts[0] > 96, parts[1] > 96, parts[2] >= 1 else { return nil }
        return (CGSize(width: parts[0], height: parts[1]), parts[2])
    }

    /// The stage size of the last focused scene in pixels. nil when none is stored. Reads `UserDefaults` only.
    static func stage() -> (width: Int, height: Int)? {
        guard let text = UserDefaults.standard.string(forKey: stageKey) else { return nil }
        let parts = text.split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, parts[0] >= 2, parts[1] >= 2 else { return nil }
        return (parts[0], parts[1])
    }
}
