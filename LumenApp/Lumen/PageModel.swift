import AppKit
import CoreGraphics
import Foundation
import LumenComponents
import LumenEdit
import LumenStore
import Observation

/// The state of the page canvas: one page (a category of a library) shown as frames in an automatic grid, and the focus that
/// leaves the page for one live scene. It holds values only. The pictures live in `FrameCache`, on the canvas render thread.
///
/// Rules (see INVARIANTS.md I-APP-PAGE-*, I-APP-RUN-1, I-APP-EDIT-4):
/// - No store read and no file read runs on the main actor. A function that needs the store reads it through `SceneHost`
///   in a detached or async context, and comes back to the main actor with a `Sendable` value.
/// - The model never calls `ShaderRenderer` (I-APP-RUN-1). It has no texture.
/// - Frames cannot be moved. `layout()` places every frame in a grid that follows the shape of the canvas area (I-APP-UI-4).
/// - The model never changes the store. Changes come from the control service through `apply(_:)` (I-APP-EDIT-4).
@MainActor
@Observable
final class PageModel {
    /// The page shown. nil before the first `show(page:)` and while a scene from a file is open with no page.
    private(set) var snapshot: PageSnapshot?
    /// What the canvas shows: a page, or one focused frame. nil until a page or a scene is shown.
    private(set) var view: CanvasView?
    /// The viewport that fits every frame of the page in the view. Only `refit()` sets it, from `fittedViewport()` (I-APP-UI-3).
    private var fit = CanvasViewport(scale: 1, originX: 0, originY: 0)
    /// What the canvas shows while the frames move to a new grid: the frames and the viewport between the old and the new state.
    /// It is a view value only: `snapshot` and `fit` already hold the new state.
    private struct Shown {
        var frames: [PageFrameInfo]
        var fit: CanvasViewport
    }
    private var layoutShown: Shown?
    /// Grows with each grid change and `adopt`. A running grid animation that finds another value ends.
    @ObservationIgnored private var layoutToken = 0
    /// Where the view zooms into a focused frame. Set only by the focus transition, nil otherwise.
    private var focusZoom: CanvasViewport?
    /// How the view shows the page: the fitted viewport, or the focus transition while a frame zooms into focus.
    /// The user cannot change it (I-APP-UI-3).
    var viewport: CanvasViewport { focusZoom ?? layoutShown?.fit ?? fit }
    /// The selected frame. nil for none. A selection is not stored.
    private(set) var selection: SceneRef?
    /// The size of the canvas view in view points. The view sets it; `refit()` reads it.
    var viewSize: CGSize = .zero
    /// Pixels for one view point. The view sets it; the cache plan reads it.
    var backingScale = 2.0
    /// True until every on-screen frame has a picture (the spinner). Set by the canvas, which owns the cache.
    private(set) var isFilling = false
    /// How many planned frames have a picture, and how many are planned, while the page fills.
    private(set) var fillDone = 0
    private(set) var fillTotal = 0
    /// A frame to select when the page that holds it arrives (a duplicate that the store made).
    @ObservationIgnored private var pendingSelection: SceneRef?
    /// Grows when the scene JSON of a frame may have changed or a scene was added: the canvas reads the sources again.
    private(set) var sourcesRevision = 0
    /// The frames of the shown page whose scene is dynamic (`SceneMotion.isDynamic`), with their loop (I-APP-PAGE-5). The canvas plays
    /// their animation. Set by `classifyMotion(_:)`, off the main thread, so it may lag one edit behind the frame digest.
    private(set) var motionFrames: [SceneRef: FrameMotionInfo] = [:]
    @ObservationIgnored private let motionIndex = SceneMotionIndex()
    @ObservationIgnored private var motionToken = 0
    /// Frames whose picture must be drawn again although their digest did not change (the focus ended).
    @ObservationIgnored private(set) var invalidations: Set<SceneRef> = []
    /// True while the live editor covers the canvas: the canvas draws nothing then, and its display link is paused.
    var isCovered = false
    /// The frame under the pointer. nil for none. The frame names read it (a frame shows its name in a capsule when the names are hidden).
    private(set) var hovered: SceneRef?
    /// Grows when the canvas must take the keyboard focus again (the live editor went away).
    private(set) var responderRequest = 0
    /// Runs when the view size changed (`AppModel` saves it for the next launch, debounced).
    @ObservationIgnored var onViewSizeChange: (() -> Void)?
    /// Grows with each `show(page:)` and `adopt`. A `show` that finds another value after its read is not the latest request: it ends.
    @ObservationIgnored private var showToken = 0

    /// Where the pages come from. The host is `Sendable`.
    @ObservationIgnored private let host: SceneHost
    @ObservationIgnored private var animationToken = 0

    init(host: SceneHost) {
        self.host = host
    }

    // MARK: Showing a page

    /// Shows the page `key` (`<library id>/<category id>`) with every frame fitted in the view.
    /// - Requires: `key` has the form `<library id>/<category id>`.
    /// - Ensures: the snapshot is read off the main actor (`SceneHost.database.page`); then `view == .page(key)`, `selection`
    ///   is nil, `snapshot` is the page, and `refit()` ran. The frames then fill in render order (`cacheRequests()`).
    /// - Ensures: when the key names no page, `snapshot` and `view` do not change and the failure is logged (it is not thrown:
    ///   the callers that need a thrown error, `AppCanvas.show(page:)`, read the store first).
    /// - Ensures: returns true when this call showed the page. It returns false when the page cannot be read, or when a newer
    ///   `show(page:)` or `adopt` came while the page was read: the result of the older request is dropped.
    @discardableResult
    func show(page key: String) async -> Bool {
        showToken += 1
        let token = showToken
        let page: PageSnapshot
        do {
            page = try await host.database.page(key)
        } catch {
            NSLog("Lumen: the page %@ cannot be read: %@", key, "\(error)")
            return false
        }
        guard token == showToken else { return false }
        adopt(view: .page(key), snapshot: page)
        storeView()
        return true
    }

    /// Shows the first page of `keys` that the store can read.
    /// - Ensures: `shown` is that page (nil when none can be read); `failed` lists the keys before it that could not be read.
    func showFirstReadable(of keys: [String]) async -> (shown: String?, failed: [String]) {
        var failed: [String] = []
        for key in keys {
            if await show(page: key) { return (key, failed) }
            failed.append(key)
        }
        return (nil, failed)
    }

    /// Takes a page that was read before (the launch read it off the main thread).
    /// - Ensures: `view` is the argument, `snapshot` is the page with its frames in the grid of `laidOut` (no animation), the selection
    ///   is the focused frame (or nil), and the page is fitted.
    func adopt(view newView: CanvasView, snapshot page: PageSnapshot) {
        showToken += 1
        if snapshot?.category.id != page.category.id {
            // A frame that a duplicate of the old page waits for is not on this page.
            pendingSelection = nil
        }
        animationToken += 1
        layoutToken += 1
        layoutShown = nil
        hovered = nil
        invalidations = []
        focusZoom = nil
        snapshot = Self.laidOut(page, viewSize: layoutSize)
        view = newView
        UserDefaults.standard.set(page.category.id, forKey: Self.lastPageKey(library: page.category.libraryID))
        if case .focused(_, let sceneID) = newView, let frame = page.frames.first(where: { $0.ref.scene == sceneID }) {
            selection = frame.ref
        } else {
            selection = nil
        }
        sourcesRevision += 1
        refit()
    }

    // MARK: Layout

    /// The size that the grid follows: the view, or the size of the last launch while the view has none.
    private var layoutSize: CGSize {
        viewSize.width > 96 && viewSize.height > 96 ? viewSize : (LaunchSizes.canvas()?.size ?? viewSize)
    }

    /// The padding that the fit keeps around the page, in view points.
    nonisolated static let fitPadding = 48.0

    /// The width / height of the area that shows the page: the view without the fit padding and the dock reserve.
    /// `PageLayout.defaultAspect` when the view is too small to have such an area.
    nonisolated static func layoutAspect(viewSize: CGSize) -> Double {
        let width = viewSize.width - 2 * fitPadding
        let height = viewSize.height - dockReserve - 2 * fitPadding
        guard width > 0, height > 0 else { return PageLayout.defaultAspect }
        return width / height
    }

    /// `page` with every frame in the grid for a view of `viewSize` points: the ONE function that places frames (I-APP-UI-4).
    /// The app and the launch pre-render (`FramePrewarm`) both call it, so the pictures of a launch have the size that the window shows.
    /// - Ensures: the frames keep their order and their sizes; only `rect` and `bounds` change. The result depends on the sizes, the
    ///   order and `viewSize` only.
    nonisolated static func laidOut(_ page: PageSnapshot, viewSize: CGSize) -> PageSnapshot {
        let sizes = page.frames.map {
            FrameSize(sceneID: $0.ref.scene, width: Int($0.rect.width.rounded()), height: Int($0.rect.height.rounded()))
        }
        let placed = PageLayout.automatic(sizes, aspect: layoutAspect(viewSize: viewSize))
        var result = page
        for (index, frame) in placed.enumerated() where index < result.frames.count { result.frames[index].rect = frame.rect }
        result.bounds = PageLayout.bounds(of: placed)
        return result
    }

    /// Places the frames of `page` and fits the view. It runs on a view size change, a snapshot and `adopt`. The frames move to a new
    /// grid in 0.25 s when `animated` and the user does not ask for reduced motion. A running animation goes on when the grid did not change.
    private func layout(_ page: PageSnapshot, animated: Bool) {
        let oldFrames = frames
        let oldFit = layoutShown?.fit ?? fit
        let laid = Self.laidOut(page, viewSize: layoutSize)
        let changed = !Self.samePlaces(snapshot?.frames ?? [], laid.frames)
        snapshot = laid
        refit()
        guard changed else { return }
        layoutToken += 1
        layoutShown = nil
        guard animated, !oldFrames.isEmpty, isPageView, !isCovered, viewSize.width > 0, viewSize.height > 0,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let from = Dictionary(oldFrames.map { ($0.ref, $0.rect) }, uniquingKeysWith: { first, _ in first })
        layoutShown = blended(from: from, fromFit: oldFit, progress: 0)
        let token = layoutToken
        Task { [weak self] in await self?.animateLayout(token: token, from: from, fromFit: oldFit) }
    }

    private static func samePlaces(_ first: [PageFrameInfo], _ second: [PageFrameInfo]) -> Bool {
        first.count == second.count && zip(first, second).allSatisfy { $0.ref == $1.ref && $0.rect == $1.rect }
    }

    /// The frames and the viewport between the state in `from` and the new state (`snapshot` and `fit`).
    private func blended(from: [SceneRef: FrameRect], fromFit: CanvasViewport, progress: Double) -> Shown {
        let frames = (snapshot?.frames ?? []).map { frame -> PageFrameInfo in
            guard let start = from[frame.ref] else { return frame }
            var shown = frame
            shown.rect = FrameRect(
                x: start.x + (frame.rect.x - start.x) * progress, y: start.y + (frame.rect.y - start.y) * progress,
                width: start.width + (frame.rect.width - start.width) * progress,
                height: start.height + (frame.rect.height - start.height) * progress)
            return shown
        }
        return Shown(frames: frames, fit: Self.blend(fromFit, fit, progress: progress, size: viewSize))
    }

    private func animateLayout(token: Int, from: [SceneRef: FrameRect], fromFit: CanvasViewport, duration: Double = 0.25) async {
        let begin = ContinuousClock.now
        while token == layoutToken {
            let progress = min((ContinuousClock.now - begin) / .seconds(1) / duration, 1)
            if progress >= 1 {
                layoutShown = nil
                return
            }
            layoutShown = blended(from: from, fromFit: fromFit, progress: progress * progress * (3 - 2 * progress))
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    /// Fits every frame in the view: the ONE place that sets the fitted viewport (I-APP-UI-3).
    /// - Ensures: the fitted viewport is `fittedViewport()`. With no snapshot, no frame, or a `viewSize` not larger than 96 points
    ///   on a side (after the dock reserve), it does nothing.
    private func refit() {
        guard let fitted = fittedViewport() else { return }
        fit = fitted
    }

    /// The viewport that fits every frame, or nil when there is nothing to fit (see `refit`).
    func fittedViewport() -> CanvasViewport? {
        guard let snapshot else { return nil }
        return Self.fittedViewport(of: snapshot, viewSize: viewSize)
    }

    /// The room at the bottom of the view that the canvas dock covers, in points (the dock is about 48 points high and sits 16 points
    /// above the bottom). The fit leaves it free, so the dock never covers the centre of a frame. This is the ONE place that sets it:
    /// `refit` and the launch plan (`FramePrewarm`) fit through `fittedViewport(of:viewSize:)`.
    nonisolated static let dockReserve = 72.0

    /// The viewport that fits every frame of `page` in a view of `viewSize` points (a launch plans with it before a view exists).
    nonisolated static func fittedViewport(of page: PageSnapshot, viewSize: CGSize) -> CanvasViewport? {
        let height = viewSize.height - dockReserve
        guard !page.frames.isEmpty, viewSize.width > 96, height > 96 else { return nil }
        let bounds = page.bounds ?? union(of: page.frames)
        // A view that is `dockReserve` shorter puts the page in its top part: the origin is the top of the view.
        return CanvasViewport.fitting(bounds, viewWidth: viewSize.width, viewHeight: height, padding: fitPadding, capAtNativeSize: true)
    }

    /// The viewport that shows one frame with `padding` view points around it. Not capped at the native size.
    func viewport(fitting ref: SceneRef, padding: Double) -> CanvasViewport? {
        guard let frame = frame(for: ref), viewSize.width > 0, viewSize.height > 0 else { return nil }
        return CanvasViewport.fitting(frame.rect, viewWidth: viewSize.width, viewHeight: viewSize.height, padding: padding, capAtNativeSize: false)
    }

    /// The view size changed. The frames get a new grid when the shape of the area changed, and the page is fitted again, so a window
    /// resize keeps every frame in view.
    func viewSizeChanged(_ size: CGSize, scale: Double) {
        guard size != viewSize || scale != backingScale else { return }
        let wasSized = viewSize.width > 96 && viewSize.height > 96
        viewSize = size
        backingScale = scale
        if let snapshot { layout(snapshot, animated: wasSized) } else { refit() }
        onViewSizeChange?()
    }

    /// The frame under the pointer changed (nil: none).
    func setHovered(_ ref: SceneRef?) {
        if hovered != ref { hovered = ref }
    }

    /// The live editor went away: the canvas takes the keyboard focus (`PageCanvasView` reads this).
    func requestKeyboardFocus() {
        responderRequest += 1
    }

    nonisolated private static func union(of frames: [PageFrameInfo]) -> FrameRect {
        let minX = frames.map(\.rect.x).min() ?? 0
        let minY = frames.map(\.rect.y).min() ?? 0
        let maxX = frames.map(\.rect.maxX).max() ?? 0
        let maxY = frames.map(\.rect.maxY).max() ?? 0
        return FrameRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    // MARK: Focus and selection

    /// Focuses one frame: the canvas zooms to it, then the live editor shows that scene alone.
    /// - Requires: `ref` is a frame of the shown page.
    /// - Ensures: `view == .focused(page:, sceneID:)` and `selection == ref`. The model only changes its own state; opening
    ///   the live editor is `AppModel.showStoreScene`, which the caller runs (the build stage wires it).
    func focus(_ ref: SceneRef) {
        guard let key = view?.page, frame(for: ref) != nil else { return }
        view = .focused(page: key, sceneID: ref.scene)
        selection = ref
        storeView()
    }

    /// Leaves the focus: the canvas shows the page again.
    /// - Ensures: `view == .page(view.page)` with every frame fitted; `selection` is kept. The picture of the frame is marked stale, so it shows the latest document.
    ///   Does nothing when the view is not focused.
    func leaveFocus() {
        guard case .focused(let key, let sceneID) = view else { return }
        view = .page(key)
        if let frame = snapshot?.frames.first(where: { $0.ref.scene == sceneID }) { invalidations.insert(frame.ref) }
        animationToken += 1
        focusZoom = nil
        storeView()
    }

    /// Selects one frame, or none.
    /// - Ensures: `selection == ref`. A ref that is not a frame of the shown page selects none.
    func select(_ ref: SceneRef?) {
        guard let ref, frame(for: ref) != nil else {
            selection = nil
            return
        }
        selection = ref
    }

    /// Selects the next frame in reading order (`step` 1) or the previous one (`step` -1). With no selection it takes the first or the last.
    func selectNeighbor(_ step: Int) {
        let ordered = readingOrder()
        guard !ordered.isEmpty else { return }
        guard let current = selection, let index = ordered.firstIndex(where: { $0.ref == current }) else {
            selection = (step >= 0 ? ordered.first : ordered.last)?.ref
            return
        }
        selection = ordered[(index + step + ordered.count) % ordered.count].ref
    }

    /// The frames in reading order: rows from top to bottom, each row from left to right.
    func readingOrder() -> [PageFrameInfo] {
        let frames = snapshot?.frames ?? []
        return frames.sorted { first, second in
            let band = 0.5 * min(first.rect.height, second.rect.height)
            if abs(first.rect.y - second.rect.y) > band { return first.rect.y < second.rect.y }
            return first.rect.x < second.rect.x
        }
    }

    func frame(for ref: SceneRef) -> PageFrameInfo? {
        snapshot?.frames.first { $0.ref == ref }
    }

    /// The frames as the canvas draws them: in the grid, or between two grids while the frames move.
    var frames: [PageFrameInfo] {
        layoutShown?.frames ?? snapshot?.frames ?? []
    }

    /// The frame under a view point: the last frame that contains it (the one drawn on top).
    func frameRef(atViewX x: Double, y: Double) -> SceneRef? {
        let point = viewport.pagePoint(viewX: x, viewY: y)
        return frames.last { $0.rect.contains(x: point.x, y: point.y) }?.ref
    }

    // MARK: Focus transition

    /// Zooms the view into `target` (the focused frame) in `duration` seconds, eased. The user does not control it: the app runs it
    /// when a frame gets the focus. No animation when the user asks for reduced motion. `leaveFocus()` and `adopt` end it.
    func animateViewport(to target: CanvasViewport, duration: Double = 0.25) async {
        animationToken += 1
        let token = animationToken
        guard duration > 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, viewSize.width > 0, viewSize.height > 0 else {
            focusZoom = target
            return
        }
        let start = viewport
        let begin = ContinuousClock.now
        while token == animationToken {
            let elapsed = (ContinuousClock.now - begin) / .seconds(1)
            let progress = min(elapsed / duration, 1)
            focusZoom = Self.blend(start, target, progress: progress * progress * (3 - 2 * progress), size: viewSize)
            if progress >= 1 { return }
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    /// The viewport between two: the centre moves in a line and the scale moves in a geometric way, so a zoom feels even.
    private static func blend(_ from: CanvasViewport, _ to: CanvasViewport, progress: Double, size: CGSize) -> CanvasViewport {
        func center(_ port: CanvasViewport) -> (x: Double, y: Double) {
            (port.originX + size.width / 2 / port.scale, port.originY + size.height / 2 / port.scale)
        }
        let first = center(from)
        let second = center(to)
        let scale = from.scale * pow(to.scale / from.scale, progress)
        let centerX = first.x + (second.x - first.x) * progress
        let centerY = first.y + (second.y - first.y) * progress
        return CanvasViewport(scale: scale, originX: centerX - size.width / 2 / scale, originY: centerY - size.height / 2 / scale)
    }

    /// Selects `ref` now, or when the page that holds it arrives (a duplicate whose page the store has not sent yet).
    func selectWhenPresent(_ ref: SceneRef) {
        if frame(for: ref) != nil {
            selection = ref
        } else {
            pendingSelection = ref
        }
    }

    /// The focused frame as a store address. nil when no frame is focused.
    var focusedRef: SceneRef? {
        guard let id = focusedSceneID, let library = snapshot?.category.libraryID else { return nil }
        return SceneRef(library: library, scene: id)
    }

    /// The `UserDefaults` key of the page that a design file showed last.
    nonisolated static func lastPageKey(library: String) -> String {
        "design.lastPage.\(library)"
    }

    // MARK: Changes from the store

    /// A `pageChanged` from the store (`AppCanvas.pageChanged`): the page now has these frames.
    /// - Ensures: `snapshot` is the argument with its frames in the grid of `layout(_:animated:)`, and the page is fitted again. A frame is
    ///   rendered again only when its scene digest or its size changed (I-APP-PAGE-4: the cache compares them, not the places). A snapshot
    ///   of another page is ignored.
    /// - Ensures: when the focused scene is no longer a frame of the snapshot (moved or deleted), the model leaves the focus: the
    ///   view is `.page(view.page)` and `selection` is nil if it was that scene (as `leaveFocus()`).
    func apply(_ page: PageSnapshot) {
        guard let key = view?.page, page.category.id == key else { return }
        layout(page, animated: true)
        sourcesRevision += 1
        if let selection, !page.frames.contains(where: { $0.ref == selection }) { self.selection = nil }
        if let wanted = pendingSelection, page.frames.contains(where: { $0.ref == wanted }) {
            selection = wanted
            pendingSelection = nil
        }
        leaveFocusIfGone(from: page)
    }

    private func leaveFocusIfGone(from page: PageSnapshot) {
        guard case .focused(_, let sceneID) = view, !page.frames.contains(where: { $0.ref.scene == sceneID }) else { return }
        leaveFocus()
    }

    /// One frame's picture is stale (its scene changed in the store, for example an edit by an agent).
    /// - Ensures: only that frame renders again, at the digest `digest`. Other frames keep their pictures.
    func frameChanged(_ ref: SceneRef, digest: SceneDigest) {
        guard var page = snapshot, let index = page.frames.firstIndex(where: { $0.ref == ref }) else { return }
        if page.frames[index].sceneDigest != digest {
            page.frames[index].sceneDigest = digest
            snapshot = page
        }
        sourcesRevision += 1
    }

    /// Finds the dynamic frames of the shown page from the scene JSON that the canvas holds (the verdict is cached by scene digest).
    /// - Ensures: returns at once. The decode runs on a utility task; `motionFrames` is set on the main actor when it ends, unless
    ///   a newer call came (the older result is dropped) or the result did not change.
    func classifyMotion(_ sources: [SceneRef: PageSceneSource]) {
        let items = frames.compactMap { frame in
            sources[frame.ref].map { MotionItem(ref: frame.ref, digest: frame.sceneDigest, json: $0.json) }
        }
        motionToken += 1
        let token = motionToken
        let index = motionIndex
        Task.detached(priority: .utility) { [weak self] in
            let found = index.classify(items)
            await self?.setMotion(found, token: token)
        }
    }

    private func setMotion(_ found: [SceneRef: FrameMotionInfo], token: Int) {
        guard token == motionToken, found != motionFrames else { return }
        motionFrames = found
    }

    /// The scene JSON of a library scene may have changed, or a scene came: the canvas reads its sources again.
    func sourcesChanged() {
        sourcesRevision += 1
    }

    /// Set by the canvas, which owns the cache.
    func setFilling(_ filling: Bool, done: Int = 0, total: Int = 0) {
        if isFilling != filling { isFilling = filling }
        if fillDone != done { fillDone = done }
        if fillTotal != total { fillTotal = total }
    }

    /// The frames that the canvas draws again although their digest did not change are taken once.
    func takeInvalidations() -> Set<SceneRef> {
        defer { if !invalidations.isEmpty { invalidations = [] } }
        return invalidations
    }

    // MARK: For the render loop

    /// What the cache needs to plan, for the shown page, viewport and view size.
    /// - Ensures: one request per frame, in scene order; a frame off screen has `screenWidth == screenHeight == 0`;
    ///   `isFocused` is false for every frame (the focused scene draws in the live editor, and the page canvas only holds the
    ///   overview pictures); the screen size is in pixels (view points times the backing scale). The plan uses the fitted
    ///   viewport only, also while a frame zooms into focus, so the zoom asks for no larger picture.
    func cacheRequests() -> [FrameCachePolicy.Request] {
        Self.cacheRequests(frames: snapshot?.frames ?? [], viewport: fit, viewSize: viewSize, backingScale: backingScale, focusedScene: nil)
    }

    /// True when the view is a page: the canvas plans and draws it. While a frame is focused it plans only to fill the page once.
    var isPageView: Bool {
        if case .page = view { return true }
        return false
    }

    /// The scene id of the focused frame.
    var focusedSceneID: String? {
        if case .focused(_, let sceneID) = view { return sceneID }
        return nil
    }

    nonisolated static func cacheRequests(
        frames: [PageFrameInfo], viewport: CanvasViewport, viewSize: CGSize, backingScale: Double, focusedScene: String?
    ) -> [FrameCachePolicy.Request] {
        let center = (x: viewSize.width / 2, y: viewSize.height / 2)
        return frames.map { frame in
            let rect = viewport.viewRect(of: frame.rect)
            let onScreen = rect.maxX > 0 && rect.x < viewSize.width && rect.maxY > 0 && rect.y < viewSize.height
            return FrameCachePolicy.Request(
                sceneID: frame.ref.scene,
                nativeWidth: max(Int(frame.rect.width.rounded()), 1),
                nativeHeight: max(Int(frame.rect.height.rounded()), 1),
                screenWidth: onScreen ? rect.width * backingScale : 0,
                screenHeight: onScreen ? rect.height * backingScale : 0,
                isFocused: frame.ref.scene == focusedScene,
                distanceFromCenter: hypot(rect.x + rect.width / 2 - center.x, rect.y + rect.height / 2 - center.y))
        }
    }

    // MARK: Launch

    /// The view of the last session (`UserDefaults` key `canvas.view`, JSON of `CanvasView`). It replaces `library.category`
    /// and the `LastSession` scene for a launch.
    /// - Ensures: nil when the key is missing or does not decode. Reads `UserDefaults` only, so a launch may call it off the main actor.
    nonisolated static func storedView() -> CanvasView? {
        guard let data = UserDefaults.standard.data(forKey: viewKey) else { return nil }
        return try? JSONDecoder().decode(CanvasView.self, from: data)
    }

    /// Writes `view` to `UserDefaults` key `canvas.view`. Removes the key when `view` is nil.
    func storeView() {
        guard let view, let data = try? JSONEncoder().encode(view) else {
            UserDefaults.standard.removeObject(forKey: Self.viewKey)
            return
        }
        UserDefaults.standard.set(data, forKey: Self.viewKey)
    }

    nonisolated static let viewKey = "canvas.view"
}
