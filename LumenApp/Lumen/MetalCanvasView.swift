import AppKit
import CoreImage
import MetalKit
import QuartzCore
import LumenComponents
import LumenEngine
import SwiftUI
import Synchronization

/// Live preview. The drawable size follows the view size after a resize settles. Export does not use this drawable.
///
/// The canvas draws only what the renderer draws: no stored picture stands in for a scene. Until the
/// renderer of a scene is ready the layer keeps the frame it has. `onFirstFrame` and `onLive` fire when
/// the first live frame is on screen.
///
struct MetalCanvasView: NSViewRepresentable {
    var hex: String
    var document: LumenComponents.SceneDocument
    /// The open library scene: the canvas loads it from its scene file. nil for an open document (JSON).
    var libraryScene: LibraryScene?
    /// The asset folder for an open document. A library scene has its own.
    var assetDirectory: URL?
    var sceneGeneration: Int
    var parameterEdits: [LiveParameterEdit]
    /// The media clock of a video scene (`PlaybackModel.clock`). nil for every other scene: it plays on its own time.
    var playbackClock: PlaybackClock?
    /// The spectrum analysis of the scene sound (`PlaybackModel.analysis`), for `AudioSpectrum` layers.
    var audioAnalysis: AudioAnalysis?
    /// `AppModel.timelineGeneration`: a change re-applies the document without restarting the clock.
    var timelineGeneration = 0
    var opacity: Double = 1
    var blur: Double = 0
    /// True for the outgoing canvas of a crossfade: it stops drawing and keeps its last frame, so the
    /// GPU draws one live scene, not two.
    var frozen = false
    var onFirstFrame: (() -> Void)?
    var onLive: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> CanvasMTKView {
        LaunchProfile.mark("canvas view made")
        let view = CanvasMTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.framebufferOnly = false
        // The engine writes Display P3 values with the sRGB curve (`bgra8Unorm_srgb` encodes on store). Tag
        // the layer so Core Image, which `layerUsesCoreImageFilters` brings in, does not read the pixels as
        // linear (that squares them: the picture goes dark and the grain looks coarse).
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        // The view only hosts the layer and sizes the drawable. Frames come from a display link
        // on `CanvasRenderThread`, so a GPU wait never blocks the main thread.
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.delegate = context.coordinator
        view.clearColor = Self.clearColor(hex)
        view.layerUsesCoreImageFilters = true
        view.layer?.isOpaque = false
        let coordinator = context.coordinator
        view.onLayoutChange = { [weak coordinator] view in
            coordinator?.attach(to: view)
            coordinator?.prepareIfNeeded(for: view)
        }
        view.onResizePause = { [weak coordinator] paused in
            coordinator?.setResizePaused(paused)
        }
        return view
    }

    func updateNSView(_ view: CanvasMTKView, context: Context) {
        let coordinator = context.coordinator
        coordinator.hex = hex
        coordinator.document = document
        coordinator.libraryScene = libraryScene
        coordinator.assetDirectory = assetDirectory
        coordinator.sceneGeneration = sceneGeneration
        coordinator.parameterEdits = parameterEdits
        coordinator.publish(onFirstFrame: onFirstFrame, onLive: onLive, fps: document.canvas.fps,
                            still: document.renderKind == .still, clock: playbackClock, analysis: audioAnalysis,
                            timelineGeneration: timelineGeneration)
        coordinator.setFrozen(frozen)
        Self.apply(opacity: opacity, blur: blur, to: view)
        coordinator.redrawIfEffectsChanged(opacity: opacity, blur: blur)
        coordinator.prepareIfNeeded(for: view)
    }

    static func dismantleNSView(_ view: CanvasMTKView, coordinator: Coordinator) {
        view.delegate = nil
        coordinator.stop()
    }

    /// Main thread: SwiftUI updates, scene loads, renderer swaps.
    /// Render thread: `metalDisplayLink(_:needsUpdate:)`, the only place that calls the renderer.
    /// The two share the fields marked "Guarded by `lock`".
    final class Coordinator: NSObject, MTKViewDelegate, CAMetalDisplayLinkDelegate, @unchecked Sendable {
        var hex = "#1a1a2e"
        var document = SceneTemplates.blank()
        var libraryScene: LibraryScene?
        var assetDirectory: URL?
        var sceneGeneration = 0
        var parameterEdits: [LiveParameterEdit] = []
        /// The scene a background job is loading now. Guarded by `lock`: the load queue reads it to install its result.
        private var preparingKey = ""
        /// The claim on the load of `preparingKey`. Main thread only.
        private var claim: WarmupClaim?
        private var link: CAMetalDisplayLink?
        private var linkFPS = 0
        /// The layer the display link drives. Main thread only.
        private weak var linkedLayer: CAMetalLayer?

        private let lock = NSLock()
        // Guarded by `lock`.
        private var renderer: ShaderRenderer?
        /// The scene the renderer shows.
        private var loadedKey = ""
        /// The scene the view wants now.
        private var wantedKey = ""
        private var edits: [LiveParameterEdit] = []
        private var appliedEdits = 0
        private var resetsTime = false
        private var onFirstFrame: (() -> Void)?
        private var onLive: (() -> Void)?
        private var didSignalFirstFrame = false
        private var didSignalLive = false
        private var stopped = false
        private var stubHex: String?
        /// The clock of a video scene.
        private var clock: PlaybackClock?
        /// The analysis the renderer should have. `analysisDirty`: the render thread has not given it to the renderer yet.
        private var wantedAnalysis: AudioAnalysis?
        private var analysisDirty = false
        /// The document JSON of a timeline edit that the render thread has not applied yet.
        private var pendingTimeline: Data?
        private var timelineAssetDirectory: URL?
        /// The renderer holds a timeline edit that no scene file has, so it must not be parked in `SceneWarmup`.
        private var timelineEdited = false

        // Render thread only.
        private var lastTimestamp: CFTimeInterval?
        private var resizePaused = false
        private var frozen = false
        /// The scene's own frame rate. A still (fps 0) draws once a second.
        private var sceneRate = 0
        /// The scene is a still (`meta.kind`). After one complete frame the display link pauses.
        private var isStill = false
        private var stillDone = false
        private var publishedKey: String?
        private var publishedEditCount = 0
        // Main thread only.
        private var publishedAnalysis: AudioAnalysis?
        private var publishedTimelineGeneration = 0
        private var publishedSceneGeneration = -1
        // Render thread only.
        private var lastShownTime: Double?
        /// Render thread. Paused video scene: draw until this host time after a change; the last drawable size.
        private var settleUntil: CFTimeInterval = 0
        private var lastDrawableSize = (0, 0)
        private static let pausedSettleSeconds: CFTimeInterval = 2
        /// Run at 60 fps until the next complete frame: a new scene, or a resize that ended, must not
        /// wait for a slow scene's next tick (up to 1 s for a still).
        private var wantsPromptFrame = true

        /// The library scene's composite id. nil for a file scene.
        private var librarySceneID: String? { libraryScene?.id }

        private var sceneKey: String {
            librarySceneID.map { "library:\($0)" } ?? "file:\(sceneGeneration):\(document.id)"
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        /// Start frames for this view's layer on the render thread. The layer exists once the view is in a window.
        func attach(to view: MTKView) {
            guard view.window != nil, !locked({ stopped }) else { return }
            guard let layer = view.layer as? CAMetalLayer else {
                NSLog("Lumen: the canvas view has no CAMetalLayer, so it cannot draw.")
                return
            }
            guard layer !== linkedLayer else { return }
            linkedLayer = layer
            CanvasRenderThread.shared.perform { [self] in
                self.link?.invalidate()
                let link = CAMetalDisplayLink(metalLayer: layer)
                link.delegate = self
                link.isPaused = self.resizePaused || self.frozen
                link.add(to: .current, forMode: .default)
                self.link = link
                self.applyRate()
            }
        }

        /// What changed since the last `publish`.
        private struct Changes {
            var key: Bool
            var reopened: Bool
            var analysis: Bool
            var timeline: Bool
        }

        /// Hand the latest SwiftUI state to the render thread.
        func publish(onFirstFrame: (() -> Void)?, onLive: (() -> Void)?, fps: Double, still: Bool,
                 clock: PlaybackClock?, analysis: AudioAnalysis?, timelineGeneration: Int) {
            let key = sceneKey
            let edits = parameterEdits
            let stub = StubRenderer.forcesStub ? StubRenderer.displayHex(for: document) : nil
            let changes = takeChanges(key: key, analysis: analysis, timelineGeneration: timelineGeneration)
            let timelineAssets = libraryScene?.assetDirectory ?? assetDirectory
            let json = (changes.timeline || changes.reopened) && !changes.key ? try? SceneStore.encoder().encode(document) : nil
            locked {
                self.onFirstFrame = onFirstFrame
                self.onLive = onLive
                self.wantedKey = key
                self.edits = edits
                self.stubHex = stub
                self.clock = clock
                self.share(changes, document: json, assets: timelineAssets, analysis: analysis)
            }
            // A still draws one complete frame, then the link pauses. A new scene or a parameter edit wakes it.
            let stateChanged = changes.key || edits.count != publishedEditCount || changes.timeline || changes.analysis
            publishedKey = key
            publishedEditCount = edits.count
            CanvasRenderThread.shared.perform { [self] in
                self.isStill = still
                if stateChanged || !still { self.wakeStill() }
            }
            publishRate(fps)
        }

        /// Main thread. Compares the state with the last publish and remembers it.
        private func takeChanges(key: String, analysis: AudioAnalysis?, timelineGeneration: Int) -> Changes {
            let changes = Changes(
                key: key != publishedKey, reopened: sceneGeneration != publishedSceneGeneration,
                analysis: analysis != publishedAnalysis, timeline: timelineGeneration != publishedTimelineGeneration)
            publishedAnalysis = analysis
            publishedTimelineGeneration = timelineGeneration
            publishedSceneGeneration = sceneGeneration
            return changes
        }

        /// Call with `lock` held. Gives the render thread the analysis and the new document of this publish.
        private func share(_ changes: Changes, document json: Data?, assets: URL?, analysis: AudioAnalysis?) {
            if changes.analysis {
                wantedAnalysis = analysis
                analysisDirty = true
            }
            if changes.key {
                pendingTimeline = nil
                timelineEdited = false
            } else if changes.timeline, let json {
                sendDocument(json, assets: assets, edited: true)
            } else if changes.reopened, timelineEdited, let json {
                // The same library scene opened again: the renderer still shows the old edits.
                sendDocument(json, assets: assets, edited: false)
            }
        }

        /// Call with `lock` held. The new document holds the values of every live edit that the model has now, so those edits
        /// count as applied: an old parameter value must never go on top of a newer document.
        private func sendDocument(_ json: Data, assets: URL?, edited: Bool) {
            pendingTimeline = json
            timelineAssetDirectory = assets
            timelineEdited = edited
            appliedEdits = edits.count
        }

        private func publishRate(_ fps: Double) {
            let rate = min(max(Int(fps.rounded()), 1), 60)
            guard rate != linkFPS else { return }
            linkFPS = rate
            CanvasRenderThread.shared.perform { [self] in
                self.sceneRate = rate
                self.applyRate()
            }
        }

        /// Render thread only. Start drawing again after a still stopped.
        private func wakeStill() {
            guard stillDone else { return }
            stillDone = false
            wantsPromptFrame = true
            lastTimestamp = nil
            applyRate()
            link?.isPaused = frozen || resizePaused
        }

        /// Main thread. The layer's blur and opacity filters show only on the next presented frame, so a canvas
        /// that draws nothing new (a paused video scene, a finished still) would keep the crossfade blur.
        private var shownEffects: (opacity: Double, blur: Double)?
        func redrawIfEffectsChanged(opacity: Double, blur: Double) {
            if let shownEffects, shownEffects.opacity == opacity, shownEffects.blur == blur { return }
            shownEffects = (opacity, blur)
            requestPromptFrame()
        }

        /// Draw the next complete frame at once instead of at the scene's next tick.
        private func requestPromptFrame() {
            CanvasRenderThread.shared.perform { [self] in
                self.wantsPromptFrame = true
                self.applyRate()
                self.stillDone = false
                self.link?.isPaused = self.frozen || self.resizePaused
            }
        }

        /// Render thread only.
        private func applyRate() {
            guard let link else { return }
            let value = Float(wantsPromptFrame || sceneRate == 0 ? 60 : sceneRate)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(value, 30), maximum: value, preferred: value)
        }

        /// While the view resizes, stop drawing: the layer keeps the last frame, scaled to fit.
        /// The scene clock stops too, so the scene goes on from the same moment when it draws again.
        func setResizePaused(_ paused: Bool) {
            CanvasRenderThread.shared.perform { [self] in
                guard self.resizePaused != paused else { return }
                self.resizePaused = paused
                self.link?.isPaused = paused || self.frozen
                if !paused {
                    self.lastTimestamp = nil
                    self.stillDone = false
                    self.link?.isPaused = self.frozen
                    self.wantsPromptFrame = true
                    self.applyRate()
                }
            }
        }

        /// Stop or restart drawing for the outgoing side of a crossfade. The layer keeps its last frame.
        func setFrozen(_ value: Bool) {
            CanvasRenderThread.shared.perform { [self] in
                guard self.frozen != value else { return }
                self.frozen = value
                self.link?.isPaused = value || self.resizePaused
                if !value {
                    self.lastTimestamp = nil
                    if self.stillDone { self.link?.isPaused = true }
                }
            }
        }

        func stop() {
            let parked = locked { () -> (renderer: ShaderRenderer, key: String, editIDs: [Int])? in
                stopped = true
                onFirstFrame = nil
                onLive = nil
                defer { renderer = nil }
                guard let renderer, !loadedKey.isEmpty, !timelineEdited else { return nil }
                return (renderer, loadedKey, edits.prefix(appliedEdits).map(\.id))
            }
            // After the lock: `SceneWarmup` can call `receive`, which takes the lock.
            if let claim { SceneWarmup.shared.cancel(claim) }
            claim = nil
            // A frame on the render thread can still be using this renderer. Any later user draws on the
            // same thread, after that frame, so they never overlap.
            if let parked {
                SceneWarmup.shared.park(WarmRenderer(parked.renderer), key: parked.key,
                                        generation: sceneGeneration, editIDs: parked.editIDs)
            }
            CanvasRenderThread.shared.perform { [self] in
                self.link?.invalidate()
                self.link = nil
            }
        }

        /// Ask `SceneWarmup` for the scene's renderer when the scene changes. The old renderer keeps drawing
        /// until the new one is ready.
        func prepareIfNeeded(for view: MTKView) {
            guard !StubRenderer.forcesStub else { return }
            let key = sceneKey
            // One snapshot: the load queue can install a renderer between two separate reads.
            let (isStopped, loaded, preparing) = locked { (stopped, loadedKey, preparingKey) }
            guard !isStopped, key != loaded, key != preparing, let device = view.device else { return }
            // Wait for layout. `onLayoutChange` calls this again once the view has a size.
            let size = Self.pixelSize(of: view)
            guard size.width >= 2, size.height >= 2 else { return }
            guard let source = warmupSource() else {
                NSLog("ShaderRenderer preview failed: the open document did not encode.")
                return
            }
            // An earlier scene that this view no longer wants.
            if let claim { SceneWarmup.shared.cancel(claim) }
            locked {
                preparingKey = key
                didSignalLive = false
            }
            let request = WarmupRequest(key: key, source: source, edits: parameterEdits, size: size)
            let generation = sceneGeneration
            LaunchProfile.mark("renderer claimed")
            // A kept renderer (a launch warm-up, or a scene that left the screen) arrives before `claim`
            // returns. A load arrives on the load queue, and goes to the render thread from there: through the
            // main queue, the first frame of a launch waited 250 ms more (measured 2026-11-29).
            claim = SceneWarmup.shared.claim(request, device: device) { [weak self] outcome in
                if let self {
                    self.receive(outcome, request: request, generation: generation)
                } else if case .ready(let renderer, let origin, _) = outcome {
                    Self.park(renderer, origin: origin, request: request, generation: generation)
                }
            }
        }

        /// What `SceneWarmup` loads for the open scene: the library scene file, or the open document as JSON.
        private func warmupSource() -> WarmupRequest.Source? {
            if let libraryScene {
                return .library(sceneID: libraryScene.id, json: libraryScene.encoded, assetDirectory: libraryScene.assetDirectory)
            }
            guard let json = try? SceneStore.encoder().encode(document) else { return nil }
            return .document(json: json, assetDirectory: assetDirectory)
        }

        /// Keep a renderer that no view wants. The scene may come back.
        private static func park(_ renderer: WarmRenderer, origin: WarmupOutcome.Origin, request: WarmupRequest, generation: Int) {
            var kept = generation
            if case .parked(let earlier) = origin { kept = earlier }
            SceneWarmup.shared.park(renderer, key: request.key, generation: kept, editIDs: request.edits.map(\.id))
        }

        /// Any thread (the main thread for a kept renderer, the load queue for a load). Gives the renderer to
        /// the render thread when this view still waits for that scene. If not, the renderer is parked.
        private func receive(_ outcome: WarmupOutcome, request: WarmupRequest, generation: Int) {
            switch outcome {
            case .ready(let warm, let origin, let applied):
                install(warm, origin: origin, applied: applied, request: request, generation: generation)
            case .failed(let message):
                fail(message, request: request)
            }
        }

        private func install(_ warm: WarmRenderer, origin: WarmupOutcome.Origin, applied: Int,
                             request: WarmupRequest, generation: Int) {
                // The same open of a parked scene (a layout rebuild) keeps the clock. A new open starts at 0.
                var restart = false
                if case .parked(let earlier) = origin { restart = earlier != generation }
                var replaced: (renderer: ShaderRenderer, key: String, editIDs: [Int])?
                let installed = locked { () -> Bool in
                    guard !stopped, request.key == preparingKey, request.key == wantedKey else {
                        // Not wanted now. Forget the wait, so a later return to this scene claims it again.
                        if request.key == preparingKey { preparingKey = "" }
                        return false
                    }
                    preparingKey = ""
                    // The renderer of the scene that leaves: keep it, so a switch back draws at once.
                    if let renderer, !loadedKey.isEmpty, loadedKey != request.key, !timelineEdited {
                        replaced = (renderer, loadedKey, edits.prefix(appliedEdits).map(\.id))
                    }
                    renderer = warm.renderer
                    loadedKey = request.key
                    appliedEdits = applied
                    resetsTime = restart
                    analysisDirty = true
                    if origin != .loaded { didSignalLive = false }
                    return true
                }
                guard installed else {
                    Self.park(warm, origin: origin, request: request, generation: generation)
                    return
                }
                // A frame on the render thread can still use the old renderer. Its next user draws on the same
                // thread, after that frame.
                if let replaced {
                    SceneWarmup.shared.park(WarmRenderer(replaced.renderer), key: replaced.key,
                                            generation: generation - 1, editIDs: replaced.editIDs)
                }
                LaunchProfile.mark("renderer installed")
                requestPromptFrame()
        }

        private func fail(_ message: String, request: WarmupRequest) {
                NSLog("ShaderRenderer preview failed: \(message)")
                // Nothing more will come: end the loading state, so the spinner does not stay.
                let callbacks = locked { () -> [(() -> Void)?] in
                    guard !stopped, request.key == preparingKey else { return [] }
                    preparingKey = ""
                    guard request.key == wantedKey else { return [] }
                    // No renderer shows this scene. The canvas draws nothing new; the layer keeps its last frame.
                    renderer = nil
                    loadedKey = request.key
                    return [takeFirstFrameCallback(), takeLiveCallback()]
                }
                DispatchQueue.main.async { callbacks.forEach { $0?() } }
        }

        /// `CanvasMTKView.onLayoutChange` handles size changes.
        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        /// The view is paused. Frames come from the display link.
        func draw(in view: MTKView) {}

        // MARK: Render thread

        func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
            let now = update.targetPresentationTimestamp
            let delta = lastTimestamp.map { max(now - $0, 0) } ?? 0
            lastTimestamp = now

            lock.lock()
            if stopped {
                lock.unlock()
                return
            }
            if let stubHex {
                let callbacks = [takeFirstFrameCallback(), takeLiveCallback()].compactMap { $0 }
                lock.unlock()
                clearStub(update.drawable, hex: stubHex)
                DispatchQueue.main.async { callbacks.forEach { $0() } }
                return
            }
            // Until the load is done, draw nothing: the layer keeps the frame it has (the scene before, or
            // nothing at launch), and `CanvasEditorView` shows a spinner when the load is slow.
            guard let renderer, loadedKey == wantedKey else {
                lock.unlock()
                return
            }
            let work = takeLiveWork()
            lock.unlock()

            do {
                let changed = try apply(work, to: renderer)
                guard try draw(renderer, into: update.drawable, work: work, changed: changed, now: now, delta: delta) else { return }
                finishFrame(renderer, changed: changed, restart: work.restart)
            } catch {
                NSLog("ShaderRenderer preview failed: \(String(describing: error))")
            }
        }

        /// Render thread. After a drawn frame: end the prompt frame rate, pause a finished still, and tell the
        /// view that a live frame is on screen.
        private func finishFrame(_ renderer: ShaderRenderer, changed: Bool, restart: Bool) {
            guard renderer.lastFrameReady else { return }
            if wantsPromptFrame {
                wantsPromptFrame = false
                applyRate()
            }
            if isStill, !changed, !restart {
                stillDone = true
                self.link?.isPaused = true
            }
            let callbacks = locked { [takeFirstFrameCallback(), takeLiveCallback()].compactMap { $0 } }
            if !callbacks.isEmpty {
                LaunchProfile.markLiveFrame()
                DispatchQueue.main.async { callbacks.forEach { $0() } }
            }
        }

        /// What the render thread takes from the shared fields for one frame.
        private struct LiveWork {
            var pending: [LiveParameterEdit]
            var restart: Bool
            var clock: PlaybackClock?
            var analysis: AudioAnalysis??
            var timelineJSON: Data?
            var timelineAssets: URL?
        }

        /// Call with `lock` held.
        private func takeLiveWork() -> LiveWork {
            let work = LiveWork(
                pending: appliedEdits < edits.count ? Array(edits[appliedEdits...]) : [],
                restart: resetsTime,
                clock: clock,
                analysis: analysisDirty ? .some(wantedAnalysis) : nil,
                timelineJSON: pendingTimeline,
                timelineAssets: timelineAssetDirectory)
            appliedEdits = max(appliedEdits, edits.count)
            resetsTime = false
            analysisDirty = false
            pendingTimeline = nil
            return work
        }

        /// Render thread. Gives the renderer what changed. Returns true when the picture must change.
        private func apply(_ work: LiveWork, to renderer: ShaderRenderer) throws -> Bool {
            if work.restart, work.clock == nil {
                renderer.setTime(0)
            }
            for edit in work.pending {
                try EngineAdapter.setParameter(edit.name, value: edit.value, nodeID: edit.nodeID, on: renderer)
            }
            var changed = !work.pending.isEmpty
            if let json = work.timelineJSON {
                // Keeps the render size and the clock: the next frame shows the edit at the current time.
                try EngineAdapter.applyTimeline(json: json, assetDirectory: work.timelineAssets, to: renderer)
                changed = true
            }
            if let analysis = work.analysis {
                EngineAdapter.setAudioAnalysis(analysis, on: renderer)
                changed = true
            }
            return changed
        }

        /// Render thread. A video scene shows the clock's time for the frame it presents, and while paused and
        /// unchanged it draws nothing (the layer keeps the last frame). Returns false when it drew nothing.
        private func draw(_ renderer: ShaderRenderer, into drawable: CAMetalDrawable, work: LiveWork,
                          changed: Bool, now: CFTimeInterval, delta: CFTimeInterval) throws -> Bool {
            guard let clock = work.clock else {
                try EngineAdapter.renderFrame(drawable, delta: work.restart ? 0 : delta, on: renderer)
                return true
            }
            let time = clock.time(atHost: now)
            // While paused, keep drawing for a short time after any change. Right after a load the engine reports
            // a complete frame while photos and text rasters still arrive at their final resolution in the
            // background (`lastFrameReady` flags only missing media), and nothing else would redraw them.
            let size = (drawable.texture.width, drawable.texture.height)
            if changed || wantsPromptFrame || time != lastShownTime || size != lastDrawableSize {
                settleUntil = now + Self.pausedSettleSeconds
            }
            lastDrawableSize = size
            let incomplete = !renderer.lastFrameReady
            guard incomplete || clock.isPlaying || now < settleUntil else { return false }
            lastShownTime = time
            EngineAdapter.setTime(time, on: renderer)
            let started = CACurrentMediaTime()
            try EngineAdapter.renderFrame(drawable, delta: 0, on: renderer)
            clock.recordFrame(
                presentationTime: now,
                frameInterval: 1 / Double(wantsPromptFrame ? 60 : max(sceneRate, 1)),
                renderMilliseconds: (CACurrentMediaTime() - started) * 1000)
            return true
        }

        /// Once per scene: a live frame is on screen. Call with `lock` held.
        private func takeFirstFrameCallback() -> (() -> Void)? {
            guard !didSignalFirstFrame else { return nil }
            didSignalFirstFrame = true
            return onFirstFrame ?? {}
        }

        /// Once per scene: the live renderer drew a complete frame. Call with `lock` held.
        private func takeLiveCallback() -> (() -> Void)? {
            guard !didSignalLive else { return nil }
            didSignalLive = true
            return onLive ?? {}
        }

        private func clearStub(_ drawable: CAMetalDrawable, hex: String) {
            guard let commandBuffer = drawable.texture.device.makeCommandQueue()?.makeCommandBuffer() else { return }
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = drawable.texture
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].storeAction = .store
            descriptor.colorAttachments[0].clearColor = MetalCanvasView.clearColor(hex)
            commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)?.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        private static func pixelSize(of view: MTKView) -> LumenEngine.RenderSize {
            let size = view.drawableSize.width >= 2 ? view.drawableSize : (view as? CanvasMTKView)?.targetDrawableSize ?? view.drawableSize
            // Early layout can report a size that is not finite. Treat it as no size yet.
            guard size.width.isFinite, size.height.isFinite else { return LumenEngine.RenderSize(width: 1, height: 1) }
            return LumenEngine.RenderSize(width: max(Int(size.width.rounded()), 1), height: max(Int(size.height.rounded()), 1))
        }
    }

    static let blurFilterName = "canvasBlur"

    /// Opacity and blur for a crossfade. The blur filter is attached only while a fade runs: a filter
    /// on the layer can make Core Animation draw it offscreen, which would cost every live frame.
    /// During the fade only the filter's radius changes (key path), so the filter is not rebuilt on
    /// every animation frame.
    private static func apply(opacity: Double, blur: Double, to view: CanvasMTKView) {
        view.alphaValue = CGFloat(min(max(opacity, 0), 1))
        // The engine presents with `MTLCommandBuffer.present(_:)`, so `presentsWithTransaction` stays false.
        guard let layer = view.layer else { return }
        let radius = blur > 0.4 ? blur : 0
        if radius == 0 {
            if layer.filters != nil { layer.filters = nil }
            return
        }
        if layer.filters == nil {
            let filter = CIFilter(name: "CIGaussianBlur")
            filter?.name = blurFilterName
            filter?.setValue(radius, forKey: kCIInputRadiusKey)
            layer.filters = filter.map { [$0] }
        } else {
            layer.setValue(radius, forKeyPath: "filters.\(blurFilterName).\(kCIInputRadiusKey)")
        }
    }

    private static func clearColor(_ hex: String) -> MTLClearColor {
        let pixel = HexColor.parse(hex, fallback: HexColor.fallback)
        return MTLClearColor(
            red: Double(pixel.r) / 255,
            green: Double(pixel.g) / 255,
            blue: Double(pixel.b) / 255,
            alpha: Double(pixel.a) / 255
        )
    }
}

/// One thread with a run loop for the display links of every canvas. Frames encode here, so a
/// GPU wait (for example, a full drawable queue while a scene loads) never blocks the main thread.
/// Display link callbacks run one at a time on this thread, so two canvases never use one renderer at once.
final class CanvasRenderThread: Thread, @unchecked Sendable {
    static let shared: CanvasRenderThread = {
        let thread = CanvasRenderThread()
        thread.name = "org.ncbf.lumen.render"
        thread.qualityOfService = .userInteractive
        thread.stackSize = 32 * 1024 * 1024  // the scene walk recurses deeply: more than the 512 KB default
        thread.start()
        thread.started.wait()
        return thread
    }()

    private let started = DispatchSemaphore(value: 0)
    private var runLoop: CFRunLoop?

    override func main() {
        runLoop = CFRunLoopGetCurrent()
        // A port keeps the run loop alive when no display link is attached.
        RunLoop.current.add(NSMachPort(), forMode: .default)
        started.signal()
        while !isCancelled {
            autoreleasepool {
                _ = RunLoop.current.run(mode: .default, before: .distantFuture)
            }
        }
    }

    /// Run `block` on this thread, after the work already queued.
    func perform(_ block: @escaping () -> Void) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    /// Wake handlers by id. Render thread only: `listen` and `forget` change it there, and `wake` runs a handler there.
    private var handlers: [Int: () -> Void] = [:]
    private let nextID = Mutex(0)

    /// A new id for a wake handler. Any thread.
    func makeWakeID() -> Int {
        nextID.withLock { id in
            id += 1
            return id
        }
    }

    /// Sets the handler that `wake(_:)` runs. Call on this thread.
    func listen(_ id: Int, handler: @escaping () -> Void) {
        handlers[id] = handler
    }

    /// Removes a handler. Call on this thread.
    func forget(_ id: Int) {
        handlers[id] = nil
    }

    /// Runs the handler of `id` on this thread. Any thread: a worker uses it to tell a canvas that a texture came, with no
    /// reference to the canvas (a canvas is not `Sendable`).
    func wake(_ id: Int) {
        perform { [self] in handlers[id]?() }
    }
}

/// An `MTKView` that does not resize its drawable on every frame of a resize.
///
/// While the view changes size, the canvas pauses (`onResizePause(true)`) and the layer scales the
/// last frame to fit. When the size has not changed for `settleDelay`, or the live resize ends,
/// the drawable takes the new pixel size, the canvas resumes, and the scene draws sharp again.
final class CanvasMTKView: MTKView {
    /// How long the size must stay the same before the drawable follows it.
    var settleDelay: TimeInterval = 0.18
    /// Called after the view joins a window or its drawable changes size. The coordinator starts
    /// its display link and its scene load here.
    var onLayoutChange: ((CanvasMTKView) -> Void)?
    /// true when a resize starts, false when the drawable has its new size.
    var onResizePause: ((Bool) -> Void)?
    private var resizing = false
    private var pendingResize: DispatchWorkItem?

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        autoResizeDrawable = false
        // When the drawable and the view differ (a resize that has not settled, a first layout pass),
        // keep the frame's aspect. Never stretch it.
        layerContentsPlacement = .scaleProportionallyToFit
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scheduleDrawableResize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyDrawableSize()
        onLayoutChange?(self)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyDrawableSize()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        applyDrawableSize()
    }

    /// The view size in pixels. `convertToBacking` can return a size that is not finite for this
    /// SwiftUI-hosted view, so use the window scale factor.
    var targetDrawableSize: CGSize {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let width = bounds.width * scale
        let height = bounds.height * scale
        guard width.isFinite, height.isFinite else { return drawableSize }
        return CGSize(width: max(width.rounded(), 1), height: max(height.rounded(), 1))
    }

    private func scheduleDrawableResize() {
        pendingResize?.cancel()
        let target = targetDrawableSize
        guard target != drawableSize else {
            // Back at the drawn size (a drag that came back): resume now.
            if resizing { applyDrawableSize() }
            return
        }
        // No frame yet: size it now so the first frame is sharp.
        if drawableSize.width < 2 || drawableSize.height < 2 || window == nil {
            applyDrawableSize()
            return
        }
        if !resizing {
            resizing = true
            onResizePause?(true)
        }
        let work = DispatchWorkItem { [weak self] in
            self?.applyDrawableSize()
        }
        pendingResize = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay, execute: work)
    }

    private func applyDrawableSize() {
        pendingResize?.cancel()
        pendingResize = nil
        let target = targetDrawableSize
        // The display link takes drawables from the layer, and MTKView passes its size to the layer
        // only when MTKView draws, which it does not do here. Without this the layer falls back to
        // bounds x contentsScale (1), so the canvas drew at half the native pixel size.
        if let metalLayer = layer as? CAMetalLayer {
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            if metalLayer.contentsScale != scale {
                metalLayer.contentsScale = scale
            }
            if metalLayer.drawableSize != target {
                metalLayer.drawableSize = target
            }
        }
        if drawableSize != target {
            drawableSize = target
            onLayoutChange?(self)
        }
        if resizing {
            resizing = false
            onResizePause?(false)
        }
    }

}
