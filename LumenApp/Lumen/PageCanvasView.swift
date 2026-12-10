import AppKit
import LumenComponents
import LumenEngine
import LumenStore
import MetalKit
import QuartzCore
import SwiftUI
import Synchronization

/// The scene JSON and asset folder of one frame, copied from the libraries that the app holds in memory (no store read for a frame).
struct PageSceneSource: Sendable {
    var json: Data
    var assetDirectory: URL?
}

/// Where the canvas gets the scene JSON of a frame: the libraries that the app holds in memory (`AppModel`).
@MainActor
protocol PageSceneProviding: AnyObject {
    func pageSource(_ ref: SceneRef) -> PageSceneSource?
}

/// Everything the render thread needs for one update, as plain values. The main thread builds it; the render thread reads it.
struct PageRenderState: Sendable {
    var pageKey: String
    var frames: [PageFrameInfo]
    var requests: [FrameCachePolicy.Request]
    var viewport: CanvasViewport
    var selection: SceneRef?
    var backingScale: Double
    /// Linear Display P3.
    var background: SIMD4<Float>
    var placeholder: SIMD4<Float>
    var accent: SIMD4<Float>
    var sources: [SceneRef: PageSceneSource]
    var sourcesRevision: Int
    var invalidated: Set<SceneRef>
    /// False while the view has no size or the live editor covers it: the canvas then draws nothing and its display link is paused.
    var isActive: Bool
    /// True when the view has a size and a page. The canvas plans then, unless a frame is focused or the editor covers it and the
    /// page has pictures already: a focused scene draws in the live editor, so the canvas plans nothing for it. A launch into a
    /// focused view fills the page once, in the background, so Back shows pictures at once.
    var canPlan: Bool
    /// The view is one focused frame (the live editor shows it, or is about to).
    var isFocused: Bool
    /// The live editor covers the canvas.
    var isCovered: Bool
    /// The drawable size in pixels.
    var drawableSize: CGSize
    /// The first frame picture ends the launch (the launch started in the page view): the render thread marks it at once.
    var endsLaunch: Bool
    /// The dynamic frames of the page and their loop (`PageModel.motionFrames`, I-APP-PAGE-5).
    var motion: [SceneRef: FrameMotionInfo]
    /// False while the window is hidden, minimised or fully occluded, or Reduce Motion is on: the frames then keep their still picture.
    var allowsMotion: Bool

    /// What a viewer can see of this state. A new state with the same value needs no redraw (I-APP-PAGE-4).
    struct Visible: Equatable {
        var viewport: CanvasViewport
        var frames: [FrameKey]
        var selection: SceneRef?
        var drawableSize: CGSize
        var colors: [SIMD4<Float>]
    }

    struct FrameKey: Equatable {
        var ref: SceneRef
        var rect: FrameRect
    }

    var visible: Visible {
        Visible(viewport: viewport, frames: frames.map { FrameKey(ref: $0.ref, rect: $0.rect) }, selection: selection,
                drawableSize: drawableSize, colors: [background, placeholder, accent])
    }
}

/// Texture results on their way from the workers to the render thread. A worker puts a result in and wakes the render thread by id;
/// the render thread takes the results out. The `Mutex` carries the non-`Sendable` texture by `sending` (see `FrameResult`).
final class FrameInbox: Sendable {
    private let wakeID = Mutex(0)
    private let results = Mutex<[FrameResult]>([])

    init(wakeID: Int = 0) {
        self.wakeID.withLock { $0 = wakeID }
    }

    /// The render thread that wakes: a canvas sets it when it takes the inbox (a launch fills an inbox before any canvas exists).
    func setWakeID(_ id: Int) {
        wakeID.withLock { $0 = id }
    }

    /// Any thread.
    func receive(_ result: sending FrameResult) {
        results.withLock { $0.append(result) }
        let id = wakeID.withLock { $0 }
        if id != 0 { CanvasRenderThread.shared.wake(id) }
    }

    /// The render thread.
    func take() -> [FrameResult] {
        var taken: [FrameResult] = []
        results.withLock { swap(&$0, &taken) }
        return taken
    }
}

/// The overview canvas: every frame of the shown page, drawn from the pictures in `FrameCache`. The focused scene does not
/// draw here: it keeps `MetalCanvasView` and its live render path.
///
/// Rules:
/// - The layer is `bgra8Unorm_srgb` with a Display P3 colour space, as `MetalCanvasView` sets it (the engine writes Display P3
///   values with the sRGB curve).
/// - The render loop runs on the canvas render thread: a `CAMetalDisplayLink` that is paused when nothing changed. Each update
///   builds `[CompositeQuad]` from the model's viewport and the cache and calls `CanvasCompositor.draw`. The main thread never
///   calls the engine (I-APP-RUN-1).
/// - The drawable is redrawn only when the viewport, a texture, the selection or the size changed (I-APP-PAGE-4).
struct PageCanvasView: NSViewRepresentable {
    let model: PageModel
    /// The scene JSON and asset folder of a frame, from the libraries in memory.
    let sources: any PageSceneProviding
    /// A double click, Return, or an accessibility press on a frame.
    let onFocus: (SceneRef) -> Void
    /// Backspace or Forward Delete while the canvas has the keyboard focus and a frame is selected.
    let onDelete: () -> Void
    /// The first drawable that shows the page was presented.
    let onFirstFrame: () -> Void
    /// True for a launch in the page view: the first frame picture is the `live frame` mark (I-APP-RUN-3).
    var endsLaunch = false
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> PageCanvasNSView {
        LaunchProfile.mark("page canvas made")
        let view = PageCanvasNSView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm_srgb
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.autoResizeDrawable = false
        view.setAccessibilityIdentifier(CanvasID.root)
        context.coordinator.bind(view)
        return view
    }

    func updateNSView(_ view: PageCanvasNSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.sources = sources
        coordinator.onFocus = onFocus
        coordinator.onDelete = onDelete
        coordinator.onFirstFrame = onFirstFrame
        coordinator.endsLaunch = endsLaunch
        coordinator.appearance = colorScheme
        coordinator.push()
    }

    static func dismantleNSView(_ view: PageCanvasNSView, coordinator: Coordinator) {
        coordinator.unbind()
    }
    /// Owns the render loop and the cache.
    /// Main thread: SwiftUI updates, the input from the view. Render thread: `metalDisplayLink(_:needsUpdate:)` and every use of `cache`.
    final class Coordinator: NSObject, CAMetalDisplayLinkDelegate {
        // MARK: Main thread
        private let model: PageModel
        private weak var view: PageCanvasNSView?
        weak var sources: (any PageSceneProviding)?
        var onFocus: (SceneRef) -> Void = { _ in }
        var onDelete: () -> Void = {}
        var onFirstFrame: () -> Void = {}
        var endsLaunch = false
        var appearance = ColorScheme.dark
        private var cachedSources: [SceneRef: PageSceneSource] = [:]
        private var cachedRevision = -1
        private var cachedPage = ""
        private var seenResponderRequest = -1
        private var observedCenters: [NotificationCenter] = []

        // MARK: Render thread
        private var link: CAMetalDisplayLink?
        private var compositor: CanvasCompositor?
        private var cache: FrameCache?
        private var pool: FrameRenderPool?
        private var inbox: FrameInbox?
        private var wakeID = 0
        private var state: PageRenderState?
        private var isDirty = false
        /// When the plan must run, in host time. nil: not needed. The size settles for 0.15 s before the plan changes.
        private var planDue: CFTimeInterval?
        private var shownFirst = false
        private var reportedFilling: Bool?
        private var reportedProgress = 0
        /// The page whose frames all had a picture once. A focused view plans only until then.
        private var filledPage: String?
        /// True when the last state planned (`planWanted`): the next state then settles a resize before it plans again.
        private var wasPlanning = false
        private var releaseTimer: Timer?
        /// The motion loop of the dynamic frames (I-APP-PAGE-5), and the newest picture of each moving frame. The pictures cover the cache
        /// pictures while the motion runs; a stop drops them, so the still picture shows again.
        private var motion: FrameMotion?
        private var motionPictures: [SceneRef: any MTLTexture] = [:]
        private var drawCount = 0
        private var lastIdleReason = ""
        private var retryTimer: Timer?
        /// Frames that a launch started before this canvas existed, until the first state tells which page this is.
        private var prewarmed: FramePrewarm.Started?
        private var stopped = false
        private static let settleSeconds: CFTimeInterval = 0.15
        private static let releaseSeconds: TimeInterval = 2

        init(model: PageModel) {
            self.model = model
        }

        // MARK: Binding

        @MainActor
        func bind(_ view: PageCanvasNSView) {
            self.view = view
            view.onResize = { [weak self] size, scale in
                self?.model.viewSizeChanged(size, scale: scale)
                self?.attachIfReady()
            }
            view.onWindow = { [weak self] in self?.attachIfReady() }
            view.wantsKeyboard = { [weak self] in self?.model.isCovered == false }
            view.onMouse = { [weak self] phase, point, clicks in self?.mouse(phase, at: point, clicks: clicks) }
            view.onHover = { [weak self] point in self?.hover(at: point) }
            view.onKey = { [weak self] event in self?.key(event) ?? false }
        }

        @MainActor
        func unbind() {
            view?.onResize = nil
            view?.onWindow = nil
            view?.wantsKeyboard = nil
            view?.onMouse = nil
            view?.onHover = nil
            view?.onKey = nil
            for center in observedCenters { center.removeObserver(self) }
            observedCenters = []
            let id = wakeID
            CanvasRenderThread.shared.perform { [self] in
                stopped = true
                link?.invalidate()
                link = nil
                releaseTimer?.invalidate()
                retryTimer?.invalidate()
                motion?.stop("the canvas went away")
                motion = nil
                motionPictures = [:]
                cache?.removeAll()
                pool?.releaseRenderers()
                cache = nil
                pool = nil
                CanvasRenderThread.shared.forget(id)
            }
        }

        /// Starts the display link once the view has a window and a layer.
        @MainActor
        private func attachIfReady() {
            guard let view, view.window != nil, wakeID == 0, let layer = view.layer as? CAMetalLayer, let device = view.device else { return }
            let id = CanvasRenderThread.shared.makeWakeID()
            wakeID = id
            observeMotionCauses(window: view.window)
            let budget = FrameCache.budget(for: device)
            CanvasRenderThread.shared.perform { [self] in
                start(layer: layer, device: device, budget: budget, wakeID: id)
            }
            push()
        }

        /// A change of the window occlusion, a minimise or Reduce Motion pushes the state again, so the motion stops or starts at once.
        /// Apple: `NSWindow.didChangeOcclusionStateNotification`, `NSWindow.didMiniaturizeNotification`, `NSWindow.didDeminiaturizeNotification`;
        /// `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification` posts on `NSWorkspace.shared.notificationCenter` only.
        @MainActor
        private func observeMotionCauses(window: NSWindow?) {
            let names: [(NotificationCenter, Notification.Name, AnyObject?)] = [
                (.default, NSWindow.didChangeOcclusionStateNotification, window), (.default, NSWindow.didMiniaturizeNotification, window),
                (.default, NSWindow.didDeminiaturizeNotification, window),
                (NSWorkspace.shared.notificationCenter, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, NSWorkspace.shared)
            ]
            for (center, name, object) in names {
                center.addObserver(self, selector: #selector(motionCauseChanged), name: name, object: object)
                observedCenters.append(center)
            }
        }

        @objc @MainActor
        private func motionCauseChanged() {
            push()
        }

        // MARK: Pushing the state to the render thread

        /// Main thread. Builds the state from the model and hands it to the render thread.
        @MainActor
        func push() {
            guard wakeID != 0, let view else { return }
            let frames = model.frames
            refreshSources(frames)
            let colors = Self.colors(for: view)
            let hasSize = model.viewSize.width > 0 && model.viewSize.height > 0 && model.snapshot != nil
            let next = PageRenderState(
                pageKey: model.view?.page ?? "", frames: frames, requests: model.cacheRequests(), viewport: model.viewport, selection: model.selection,
                backingScale: model.backingScale, background: colors.background, placeholder: colors.placeholder, accent: colors.accent,
                sources: cachedSources, sourcesRevision: cachedRevision, invalidated: model.takeInvalidations(),
                isActive: hasSize && !model.isCovered, canPlan: hasSize, isFocused: model.focusedSceneID != nil, isCovered: model.isCovered,
                drawableSize: CGSize(width: model.viewSize.width * model.backingScale, height: model.viewSize.height * model.backingScale),
                endsLaunch: endsLaunch, motion: model.motionFrames, allowsMotion: Self.allowsMotion(in: view.window))
            view.updateAccessibility(frames: frames, viewport: model.viewport, selection: model.selection) { [weak self] ref in self?.onFocus(ref) }
            takeKeyboardFocusIfRequested(view)
            CanvasRenderThread.shared.perform { [self] in apply(next) }
        }

        /// The scene JSON of each frame is read again only when the sources or the page changed.
        @MainActor
        private func refreshSources(_ frames: [PageFrameInfo]) {
            let key = model.view?.page ?? ""
            guard model.sourcesRevision != cachedRevision || key != cachedPage else { return }
            cachedSources = Dictionary(frames.compactMap { frame in sources?.pageSource(frame.ref).map { (frame.ref, $0) } }, uniquingKeysWith: { first, _ in first })
            cachedRevision = model.sourcesRevision
            cachedPage = key
            model.classifyMotion(cachedSources)
        }

        /// True while someone can see the window and wants motion: it is on screen, not minimised, not fully occluded, and Reduce Motion is off.
        @MainActor
        private static func allowsMotion(in window: NSWindow?) -> Bool {
            guard let window, window.isVisible, !window.isMiniaturized, window.occlusionState.contains(.visible) else {
                MotionLog.line("window: \(window?.isVisible ?? false) mini=\(window?.isMiniaturized ?? false) occlusion=\(window?.occlusionState.rawValue ?? 99)")
                return false
            }
            return !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }

        /// The live editor went away (Back, Escape): the canvas takes the keys again. It does not while the editor covers it.
        @MainActor
        private func takeKeyboardFocusIfRequested(_ view: PageCanvasNSView) {
            guard model.responderRequest != seenResponderRequest else { return }
            seenResponderRequest = model.responderRequest
            guard !model.isCovered else { return }
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                view.window?.makeFirstResponder(view)
            }
        }

        /// Linear Display P3 colours for the page background, the placeholder of a frame with no picture, and the selection outline.
        @MainActor
        private static func colors(for view: NSView) -> (background: SIMD4<Float>, placeholder: SIMD4<Float>, accent: SIMD4<Float>) {
            var result = (SIMD4<Float>(0.02, 0.02, 0.02, 1), SIMD4<Float>(0.05, 0.05, 0.05, 1), SIMD4<Float>(0.1, 0.3, 1, 1))
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                let background = linear(.underPageBackgroundColor)
                let label = linear(.labelColor)
                let placeholder = SIMD4<Float>(background.x + (label.x - background.x) * 0.06, background.y + (label.y - background.y) * 0.06,
                                               background.z + (label.z - background.z) * 0.06, 1)
                result = (background, placeholder, linear(.controlAccentColor))
            }
            return result
        }

        private static func linear(_ color: NSColor) -> SIMD4<Float> {
            guard let converted = color.usingColorSpace(.displayP3) else { return SIMD4(0.5, 0.5, 0.5, 1) }
            func decode(_ value: CGFloat) -> Float {
                let v = Float(value)
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return SIMD4(decode(converted.redComponent), decode(converted.greenComponent), decode(converted.blueComponent), 1)
        }

        // MARK: Render thread: start, apply, tick

        /// Render thread. Makes the compositor, the pool and the cache, and the display link.
        private func start(layer: CAMetalLayer, device: MTLDevice, budget: Int, wakeID id: Int) {
            guard !stopped else { return }
            guard let compositor = try? CanvasCompositor(device: device) else {
                NSLog("Lumen: the page canvas cannot make its compositor.")
                return
            }
            // A launch may have started the frames of its page already: its pool and inbox become this canvas's.
            let warm = FramePrewarm.shared.take()
            let box = warm?.inbox ?? FrameInbox()
            box.setWakeID(id)
            let pool = warm?.pool ?? FrameRenderPool(workers: FrameRenderPool.defaultWorkers)
            self.compositor = compositor
            self.pool = pool
            inbox = box
            let cache = FrameCache(compositor: compositor, pool: pool, budgetBytes: budget, deliver: { box.receive($0) })
            self.cache = cache
            motion = FrameMotion(wake: { CanvasRenderThread.shared.wake(id) })
            prewarmed = warm
            CanvasRenderThread.shared.listen(id) { [self] in drain() }
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = self
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.isPaused = true
            link.add(to: .current, forMode: .default)
            self.link = link
            // A state that came before the cache existed is applied now: the prewarm is seeded before any result is taken.
            if let current = state {
                state = nil
                apply(current)
            }
            drain()
        }

        /// Render thread. Takes a new state: marks what must draw and what must plan.
        private func apply(_ next: PageRenderState) {
            let previous = state
            state = next
            guard !stopped else { return }
            adoptPrewarm(previous: previous, next: next)
            for ref in next.invalidated { cache?.invalidate(ref) }
            if previous?.visible != next.visible || previous?.isActive != next.isActive { isDirty = true }
            schedulePlan(previous: previous, next: next)
            updateMotion()
            if next.isActive, isDirty || planDue != nil { wakeLink() } else if !next.isActive { link?.isPaused = true }
        }

        /// The frames of the launch belong to the page that the canvas shows first. Another page: they are not needed.
        private func adoptPrewarm(previous: PageRenderState?, next: PageRenderState) {
            if let warm = prewarmed, next.canPlan {
                prewarmed = nil
                if warm.pageKey == next.pageKey { cache?.seed(warm.jobs) } else { resetPage() }
            } else if let previous, previous.pageKey != next.pageKey {
                resetPage()
            }
        }

        /// A page change: every picture and every job of the old page goes, and the page is not filled yet.
        private func resetPage() {
            stopMotion("the page changed")
            cache?.removeAll()
            filledPage = nil
            reportedFilling = nil
            retryTimer?.invalidate()
            retryTimer = nil
        }

        /// True when the canvas plans for this state: a page view always, and a focused view or a covered canvas only until the
        /// pictures of the page were all made once (the background fill after a launch into a focused scene).
        private func planWanted(_ next: PageRenderState) -> Bool {
            guard next.canPlan else { return false }
            if next.isFocused || next.isCovered { return filledPage != next.pageKey }
            return true
        }

        private func schedulePlan(previous: PageRenderState?, next: PageRenderState) {
            let planning = planWanted(next)
            defer { wasPlanning = planning }
            guard planning else {
                planDue = nil
                return
            }
            guard next.isActive else {
                // No display link runs for a covered canvas: the background fill plans at once.
                planDue = nil
                runPlan(next)
                return
            }
            let now = CACurrentMediaTime()
            if Self.needsPlanAtOnce(previous, next, wasPlanning: wasPlanning) {
                planDue = now
            } else if previous?.requests != next.requests, planDue.map({ $0 > now }) ?? true {
                planDue = now + Self.settleSeconds
            }
        }

        /// The plan runs at once for a new page, a new frame or scene digest, a new source, an invalidation, or the first state.
        /// A change of the requests (a resize) waits until it settles, so a window resize does not start a render for each step.
        private static func needsPlanAtOnce(_ old: PageRenderState?, _ new: PageRenderState, wasPlanning: Bool) -> Bool {
            guard let old, wasPlanning else { return true }
            if old.pageKey != new.pageKey || old.sourcesRevision != new.sourcesRevision || !new.invalidated.isEmpty { return true }
            if old.frames.count != new.frames.count { return true }
            return zip(old.frames, new.frames).contains { $0.ref != $1.ref || $0.sceneDigest != $1.sceneDigest || $0.rect.width != $1.rect.width || $0.rect.height != $1.rect.height }
        }

        private func wakeLink() {
            link?.isPaused = false
        }

        /// Render thread. A worker delivered a texture.
        private func drain() {
            guard !stopped, let inbox, let cache else { return }
            takeMotionPictures()
            let results = inbox.take()
            guard !results.isEmpty else { return }
            for result in results { cache.accept(result) }
            reportFilling()
            armRetry()
            guard state?.isActive == true else { return }
            isDirty = true
            wakeLink()
        }

        func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
            guard !stopped, let state, state.isActive, let cache, let compositor else {
                link.isPaused = true
                return
            }
            runPlanIfDue(state, now: update.targetPresentationTimestamp)
            if isDirty {
                isDirty = false
                draw(state, cache: cache, compositor: compositor, into: update.drawable)
            }
            if planDue == nil, !isDirty { link.isPaused = true }
        }

        private func runPlanIfDue(_ state: PageRenderState, now: CFTimeInterval) {
            guard let due = planDue, CACurrentMediaTime() >= due else { return }
            planDue = nil
            runPlan(state)
        }

        /// Plans the textures. The release timer starts again from this plan (a plan postpones it).
        private func runPlan(_ state: PageRenderState) {
            guard let cache else { return }
            cache.update(state.requests, frames: state.frames) { ref in
                state.sources[ref].map { ($0.json, $0.assetDirectory) }
            }
            releaseTimer?.invalidate()
            releaseTimer = nil
            reportFilling()
            armRetry()
            updateMotion()
        }

        private func draw(_ state: PageRenderState, cache: FrameCache, compositor: CanvasCompositor, into drawable: CAMetalDrawable) {
            let quads = quads(viewport: state.viewport, frames: state.frames, selection: state.selection, backingScale: state.backingScale)
            drawCount += 1
            MotionLog.line("draw #\(drawCount)")
            do {
                try compositor.draw(quads, background: state.background, to: .drawable(drawable))
            } catch {
                NSLog("Lumen: the page canvas did not draw: %@", "\(error)")
                return
            }
            guard !shownFirst, quads.contains(where: { $0.texture != nil }) || state.frames.isEmpty else { return }
            shownFirst = true
            LaunchProfile.mark("first frame picture")
            if state.endsLaunch { LaunchProfile.markLiveFrame() }
            DispatchQueue.main.async { [weak self] in self?.onFirstFrame() }
            updateMotion()
        }

        /// Render thread. Tells the model whether the page still fills. When the page is full it starts the release timer.
        private func reportFilling() {
            guard let cache else { return }
            let filling = !cache.isComplete
            let progress = cache.fillProgress
            if reportedFilling != filling || (filling && reportedProgress != progress.done) {
                reportedFilling = filling
                reportedProgress = progress.done
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.model.setFilling(filling, done: progress.done, total: progress.total) }
                }
                if !filling { LaunchProfile.mark("page filled") }
            }
            if !filling { filledPage = state?.pageKey }
            armReleaseIfIdle()
            if !filling { updateMotion() }
        }

        // MARK: Render thread: motion (I-APP-PAGE-5)

        /// True when the dynamic frames of this state may move: the first complete picture of the page was drawn, nothing covers the canvas,
        /// no frame is focused, and the window and Reduce Motion allow it.
        private func movesFrames(_ state: PageRenderState) -> Bool {
            state.allowsMotion && state.isActive && !state.isFocused && !state.motion.isEmpty && shownFirst && filledPage == state.pageKey
        }

        /// Starts, updates or stops the motion for the current state. It runs on every state, on every plan and when the page is filled:
        /// the call is cheap when nothing changed. A page with no dynamic frame never starts it, so it renders and redraws nothing.
        private func updateMotion() {
            guard let motion, let cache, let state else { return }
            guard movesFrames(state) else {
                let reason = motionStopReason(state)
                if reason != lastIdleReason {
                    lastIdleReason = reason
                    MotionLog.line("idle: \(reason) (frames=\(state.motion.count) shownFirst=\(shownFirst) filled=\(filledPage == state.pageKey))")
                }
                stopMotion(reason)
                return
            }
            lastIdleReason = ""
            let targets = state.frames.compactMap { frame -> MotionTarget? in
                guard let info = state.motion[frame.ref], let source = state.sources[frame.ref], let size = cache.plannedSize(for: frame.ref) else { return nil }
                return MotionTarget(ref: frame.ref, digest: frame.sceneDigest, json: source.json, assetDirectory: source.assetDirectory,
                                    width: size.width, height: size.height, loopDuration: info.loopDuration)
            }
            guard !targets.isEmpty else {
                stopMotion("no moving frame has a planned size")
                return
            }
            motion.update(targets)
            let moving = Set(targets.map(\.ref))
            if motionPictures.keys.contains(where: { !moving.contains($0) }) {
                motionPictures = motionPictures.filter { moving.contains($0.key) }
                markDirty()
            }
        }

        private func motionStopReason(_ state: PageRenderState) -> String {
            if state.motion.isEmpty { return "no dynamic frame" }
            if !state.allowsMotion { return "window hidden, minimised or occluded, or Reduce Motion" }
            if state.isFocused || !state.isActive { return "a frame is focused or the editor covers the canvas" }
            return "the page is not filled yet"
        }

        /// Stops the loop, drops its pictures and lets the still pictures show again.
        private func stopMotion(_ reason: String) {
            guard motion?.isRunning == true || !motionPictures.isEmpty else { return }
            motion?.stop(reason)
            if !motionPictures.isEmpty {
                motionPictures = [:]
                markDirty()
            }
        }

        /// Takes the newest picture of each moving frame. A picture of an old digest (an edit came after the job started) is dropped.
        private func takeMotionPictures() {
            guard let motion else { return }
            let arrived = motion.frames.take()
            guard !arrived.isEmpty, let state, motion.isRunning else { return }
            let digests = Dictionary(state.frames.map { ($0.ref, $0.sceneDigest) }, uniquingKeysWith: { first, _ in first })
            for (ref, slot) in arrived where digests[ref] == slot.digest { motionPictures[ref] = slot.texture }
            markDirty()
        }

        private func markDirty() {
            guard state?.isActive == true else { return }
            isDirty = true
            wakeLink()
        }

        // MARK: Render thread: renderers and retries

        /// The renderers of the pool stay 2 s after the page is complete and the queue is empty, then they go (I-APP-RUN-4).
        private func armReleaseIfIdle() {
            guard releaseTimer == nil, let cache, let pool, cache.isComplete, !pool.isBusy else { return }
            armRelease()
        }

        private func armRelease() {
            let timer = Timer(timeInterval: Self.releaseSeconds, repeats: false) { [weak self] _ in self?.releaseTimerFired() }
            RunLoop.current.add(timer, forMode: .default)
            releaseTimer = timer
        }

        /// A plan that is due, a busy pool, or a retry that waits postpones the release: the timer starts again, it is not dropped.
        private func releaseTimerFired() {
            releaseTimer = nil
            guard !stopped, let pool, let cache else { return }
            if pool.isBusy || planDue != nil || cache.nextRetry != nil {
                armRelease()
                return
            }
            pool.releaseRenderers()
            LaunchProfile.note("renderers released")
        }

        /// Asks the cache again for a provisional picture when its time comes.
        private func armRetry() {
            retryTimer?.invalidate()
            retryTimer = nil
            guard let due = cache?.nextRetry else { return }
            let timer = Timer(timeInterval: max(due - CACurrentMediaTime(), 0.05), repeats: false) { [weak self] _ in self?.retryTimerFired() }
            RunLoop.current.add(timer, forMode: .default)
            retryTimer = timer
        }

        private func retryTimerFired() {
            retryTimer = nil
            guard !stopped, let state, planWanted(state) else { return }
            if state.isActive {
                planDue = CACurrentMediaTime()
                wakeLink()
            } else {
                runPlan(state)
            }
        }

        /// The quads of one update, back to front.
        /// - Requires: called on the render thread.
        /// - Ensures: one quad per frame of `frames`, in order; `rect` is `viewport.viewRect(of:)` scaled by `backingScale`
        ///   and rounded to whole pixels when the frame is drawn 1:1; the texture is the cache picture or nil (a placeholder);
        ///   the selected frame has an outline.
        func quads(viewport: CanvasViewport, frames: [PageFrameInfo], selection: SceneRef?, backingScale: Double) -> [CompositeQuad] {
            let placeholder = state?.placeholder ?? SIMD4(0.1, 0.1, 0.1, 1)
            let accent = state?.accent ?? SIMD4(0.1, 0.3, 1, 1)
            return frames.map { frame in
                let view = viewport.viewRect(of: frame.rect)
                var rect = CGRect(x: view.x * backingScale, y: view.y * backingScale, width: view.width * backingScale, height: view.height * backingScale)
                let texture = motionPictures[frame.ref] ?? cache?.texture(for: frame.ref)
                if let texture, abs(rect.width - Double(texture.width)) < 0.5, abs(rect.height - Double(texture.height)) < 0.5 {
                    rect = CGRect(x: rect.minX.rounded(), y: rect.minY.rounded(), width: Double(texture.width), height: Double(texture.height))
                }
                let selected = frame.ref == selection
                return CompositeQuad(
                    texture: texture, rect: rect, placeholder: placeholder,
                    outlineWidth: selected ? Float(2 * backingScale) : 0, outlineColor: accent)
            }
        }

        // MARK: Input (main thread)

        @MainActor
        private func hover(at point: CGPoint?) {
            model.setHovered(point.flatMap { model.frameRef(atViewX: $0.x, y: $0.y) })
        }

        /// A press selects the frame under the pointer (none on empty canvas); a double click focuses it. A drag does nothing more than a
        /// click: no frame moves (I-APP-UI-4).
        @MainActor
        private func mouse(_ phase: NSEvent.EventType, at point: CGPoint, clicks: Int) {
            guard phase == .leftMouseDown else { return }
            let hit = model.frameRef(atViewX: point.x, y: point.y)
            model.select(hit)
            if clicks >= 2, let hit { onFocus(hit) }
        }

        /// Escape clears the selection, Return focuses it, Backspace asks to delete it, Tab and the arrows move the selection
        /// to the next or the previous frame in reading order.
        /// Tab and Shift-Tab with no frame selected go on to the key loop of the window.
        @MainActor
        private func key(_ event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch event.keyCode {
            case 53:
                model.select(nil)
            case 36, 76:
                guard let selection = model.selection else { return false }
                onFocus(selection)
            case 48:
                guard model.selection != nil else { return false }
                model.selectNeighbor(flags.contains(.shift) ? -1 : 1)
            case 51, 117:
                return deleteSelection(flags)
            case 123...126:
                guard flags.isDisjoint(with: [.command, .control]), model.selection != nil else { return false }
                model.selectNeighbor(event.keyCode == 124 || event.keyCode == 125 ? 1 : -1)
            default:
                return false
            }
            return true
        }

        /// Backspace and Forward Delete ask to delete the selected frame. Not with Command, Option or Control (Command-Backspace is the
        /// menu item). Returns false when the key is not used.
        @MainActor
        private func deleteSelection(_ flags: NSEvent.ModifierFlags) -> Bool {
            guard model.selection != nil, flags.isDisjoint(with: [.command, .option, .control]) else { return false }
            onDelete()
            return true
        }
    }
}

/// One frame of the page for VoiceOver. The view keeps one element for each frame and updates it in place.
final class PageFrameAccessibilityElement: NSAccessibilityElement {
    /// The frame this element stands for.
    var ref: SceneRef?
    /// The frame in the view's coordinates (points, flipped).
    var viewRect = CGRect.zero
    var isSelected = false
    weak var canvas: NSView?
    /// Runs when VoiceOver presses the element: focuses the frame.
    var onPress: (() -> Void)?

    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }

    override func accessibilityFrame() -> NSRect {
        guard let canvas else { return .zero }
        let inWindow = canvas.convert(viewRect, to: nil)
        return canvas.window?.convertToScreen(inWindow) ?? inWindow
    }

    override func accessibilityFrameInParentSpace() -> NSRect {
        viewRect
    }

    override func isAccessibilitySelected() -> Bool {
        isSelected
    }
}

/// The `MTKView` of the page canvas. It hosts the layer and takes the input. It draws nothing itself.
///
/// Input:
/// - the view is fixed: it has no scroll, pinch or pan handler (I-APP-UI-3)
/// - a click selects, a double click focuses it; a drag does nothing more than a click (no frame moves, I-APP-UI-4)
/// - Escape clears the selection, Tab and the arrow keys move it to the next or previous frame, Return focuses it
/// - Tab and Shift-Tab with no frame selected go on to the key loop of the window
final class PageCanvasNSView: MTKView {
    var onMouse: ((_ phase: NSEvent.EventType, _ point: CGPoint, _ clicks: Int) -> Void)?
    /// The pointer moved over the view (nil: it left).
    var onHover: ((_ point: CGPoint?) -> Void)?
    var onKey: ((NSEvent) -> Bool)?
    /// The view size in points and the backing scale changed.
    var onResize: ((_ size: CGSize, _ scale: Double) -> Void)?
    /// The view joined a window.
    var onWindow: (() -> Void)?
    /// False while the live editor covers the canvas: the view does not take the keys then.
    var wantsKeyboard: (() -> Bool)?

    private var elements: [SceneRef: PageFrameAccessibilityElement] = [:]
    private var elementOrder: [SceneRef] = []
    private var visibleElements: [PageFrameAccessibilityElement] = []
    private var accessibilityFocus: (SceneRef) -> Void = { _ in }

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        // A tick with nothing to draw is cheap, and the view has no resize pause: each size is drawn.
        layerContentsPlacement = .scaleProportionallyToFit
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The page grows downward, so the view's y axis does too.
    override var isFlipped: Bool { true }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Size

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        applyDrawableSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyDrawableSize()
        onWindow?()
        // The canvas takes the keys when it joins a window, unless the live editor covers it.
        if let window, wantsKeyboard?() ?? true { window.makeFirstResponder(self) }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyDrawableSize()
    }

    /// The display link takes drawables from the layer, and MTKView passes its size to the layer only when MTKView draws, which it
    /// does not do here (the same as `CanvasMTKView`). The view size in pixels comes from the window scale factor.
    private func applyDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let width = bounds.width * scale
        let height = bounds.height * scale
        guard width.isFinite, height.isFinite, width >= 1, height >= 1 else { return }
        let target = CGSize(width: width.rounded(), height: height.rounded())
        if let metalLayer = layer as? CAMetalLayer {
            if metalLayer.contentsScale != scale { metalLayer.contentsScale = scale }
            if metalLayer.drawableSize != target { metalLayer.drawableSize = target }
        }
        if drawableSize != target { drawableSize = target }
        onResize?(bounds.size, scale)
    }

    // MARK: Input

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        onHover?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // A press outside the view is not a click on the canvas (seen 2026-12-02: a synthetic press at a negative
        // point cleared the selection). The view handles only presses inside its bounds.
        guard bounds.contains(point) else {
            super.mouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
        onMouse?(.leftMouseDown, point, event.clickCount)
    }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true { return }
        // Tab and Shift-Tab go on in the key loop of the window; the other keys go to the next responder.
        if event.keyCode == 48, let window {
            if event.modifierFlags.contains(.shift) { window.selectPreviousKeyView(self) } else { window.selectNextKeyView(self) }
            return
        }
        super.keyDown(with: event)
    }

    // MARK: Accessibility

    /// Updates the VoiceOver children in place.
    /// - Ensures: one `PageFrameAccessibilityElement` for each frame; elements are created or removed only when the list of frames
    ///   changes. Each push updates the frame, the label and the selected state of the elements. The children are the frames that
    ///   intersect the view. Each has the role button and "<frame name>, <kind>" as its label; a press focuses it.
    func updateAccessibility(frames: [PageFrameInfo], viewport: CanvasViewport, selection: SceneRef?, onFocus: @escaping (SceneRef) -> Void) {
        accessibilityFocus = onFocus
        let order = frames.map(\.ref)
        var listChanged = order != elementOrder
        if listChanged { syncElements(to: frames) }
        var visible: [PageFrameAccessibilityElement] = []
        for frame in frames {
            guard let element = elements[frame.ref] else { continue }
            let rect = viewport.viewRect(of: frame.rect)
            element.viewRect = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            element.isSelected = frame.ref == selection
            element.setAccessibilityLabel(frame.link.map { "\(frame.name), \(frame.kind.rawValue), linked copy of \($0)" } ?? "\(frame.name), \(frame.kind.rawValue)")
            if element.viewRect.intersects(bounds) { visible.append(element) }
        }
        listChanged = listChanged || visible.map(\.ref) != visibleElements.map(\.ref)
        visibleElements = visible
        if listChanged { NSAccessibility.post(element: self, notification: .layoutChanged) }
    }

    private func syncElements(to frames: [PageFrameInfo]) {
        let refs = Set(frames.map(\.ref))
        for ref in Array(elements.keys) where !refs.contains(ref) { elements[ref] = nil }
        for frame in frames where elements[frame.ref] == nil {
            let element = PageFrameAccessibilityElement()
            let ref = frame.ref
            element.ref = ref
            element.canvas = self
            element.onPress = { [weak self] in self?.accessibilityFocus(ref) }
            element.setAccessibilityRole(.button)
            element.setAccessibilityIdentifier(CanvasID.frame(ref))
            element.setAccessibilityParent(self)
            elements[ref] = element
        }
        elementOrder = frames.map(\.ref)
    }

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .group }

    override func accessibilityLabel() -> String? { "Page canvas" }

    override func accessibilityChildren() -> [Any]? {
        visibleElements
    }
}
