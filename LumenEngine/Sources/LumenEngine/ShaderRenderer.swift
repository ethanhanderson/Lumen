import Foundation
import Metal
import QuartzCore
import simd

/// Where one frame goes. Preview and export use the same renderer.
public enum RenderDestination {
    case texture(any MTLTexture)
    case drawable(CAMetalDrawable)
}

/// Metal renderer for a schema v1 scene. The module name is `LumenEngine`.
public final class ShaderRenderer {
    public let workingSpace: ColorWorkingSpace
    public private(set) var unknownComponents: [String] = []
    public private(set) var sdfGaps: [String] = []
    public private(set) var mediaWarnings: [String] = []

    private let context: MetalContext
    private let executor: PassExecutor
    private var ir: CompositionIR?
    private var document: SceneDocument?
    private var time: Double = 0
    private var size: RenderSize
    private var loop: LoopSpec?
    private var loopIndex = 0
    private var offscreen: MTLTexture?
    /// True (default) bakes the canvas tone map (ACES) into the frame, which is what a display or a preview wants.
    /// An exporter sets it false and applies the curve in `OutputTransform` (`ToneMap.aces`) or keeps the frame
    /// scene-referred (linear and EXR output): the frame then holds unclipped values, and a supersample resolve
    /// averages them before the curve. Changing it recomposes the scene.
    public var appliesSceneToneMap = true {
        didSet {
            guard oldValue != appliesSceneToneMap, let document else { return }
            ir = try? SceneComposer.compose(document, appliesToneMap: appliesSceneToneMap)
            if let ir { prewarmPipelines(for: document, composed: ir) }
            evaluatedDocument = nil
            evaluatedIR = nil
        }
    }
    /// Reuse of unchanged steps between frames (`PassExecutor` step reuse). Tests turn it off to compare.
    var stepCacheEnabled: Bool {
        get { executor.stepCacheEnabled }
        set { executor.stepCacheEnabled = newValue }
    }
    /// Limiting passes to the box that holds their content or that later passes read (`PassExecutor.regionsEnabled`). Tests turn
    /// it off to compare.
    var regionsEnabled: Bool {
        get { executor.regionsEnabled }
        set { executor.regionsEnabled = newValue }
    }
    /// Fragments built without the features a draw does not use (`PassExecutor.variantsEnabled`, I-REN-14). Tests turn it off to compare.
    var variantsEnabled: Bool {
        get { executor.variantsEnabled }
        set { executor.variantsEnabled = newValue }
    }
    /// Milliseconds the timeline evaluation and composition took for the last frame.
    public private(set) var lastComposeMs: Double = 0
    /// Milliseconds of the last offscreen frame: media upload, encoding, GPU.
    public var lastFrameMilliseconds: (media: Double, encode: Double, gpu: Double) { executor.lastFrameMs }
    /// Steps encoded and reused in the last frame.
    /// Vector Glass shapes of the last frame that were bound with their real outline (tests).
    var lastFrameVectorShapes: Int { executor.lastFrameVectorShapes }
    var lastFrameStepCounts: (executed: Int, skipped: Int) { (executor.lastFrameExecutedSteps, executor.lastFrameSkippedSteps) }
    /// Steps of the last frame drawn only inside the box a later transform reads (`PassExecutor.demandBoxes`, tests).
    var lastFrameDemandBoxes: Int { executor.lastFrameDemandBoxes }
    /// True when the scene has a timeline or `auto-animate` props: each frame recomposes.
    private var animated = false
    /// The last evaluated document and its IR, so a frame with unchanged props skips the compose.
    private var evaluatedDocument: SceneDocument?
    private var evaluatedIR: CompositionIR?
    /// Longest edge of a decoded photo. Zero keeps the file size.
    public var sourceImageMaxEdge = 0
    /// The live view does not wait while a photo decodes. Export and previews wait.
    public var waitsForMedia = true
    /// False while a photo or shape field is still decoding for the last frame.
    public private(set) var lastFrameReady = false

    public convenience init(device: MTLDevice? = nil) throws {
        try self.init(context: MetalContext.shared(device: device))
    }

    /// A renderer on its own context (tests that need a pipeline cache nobody else has filled).
    init(context: MetalContext) throws {
        self.context = context
        self.executor = PassExecutor(context: context)
        self.workingSpace = context.workingSpace
        self.size = RenderSize(width: 1, height: 1)
    }

    /// Load a scene. Unknown component names are recorded. They do not throw.
    /// - Requires: `assetDirectory` is set first if the scene names bare files (I-SCN-2).
    /// - Ensures: the next `render` draws this scene; the render size and the clock do not change.
    /// - Throws: `LumenEngineError.scene` or `.hazard` if the scene does not compose (I-REN-3).
    public func setScene(_ document: SceneDocument) throws {
        let document = assetDirectory.map { document.resolvingFiles(in: $0) } ?? document
        let composed = try SceneComposer.compose(document, appliesToneMap: appliesSceneToneMap)
        adopt(document, composed: composed, resetsExecutor: true)
    }

    /// The state change of `setScene`, after the scene composed. `resetsExecutor` false keeps the step cache and the simulation
    /// history (`updateScene`, when it can prove that safe).
    private func adopt(_ document: SceneDocument, composed: CompositionIR, resetsExecutor: Bool) {
        composeCount += 1
        if resetsExecutor { executor.resetSimulations() }
        self.document = document
        ir = composed
        animated = TimelineEvaluator.isAnimated(document)
        hasClock = TimelineEvaluator.containsClock(document.root)
        prefetchedSecond = Int.min
        evaluatedDocument = nil
        evaluatedIR = nil
        // Layers a timeline shows later (for example the next photo) are not in the first IR. The first
        // `render` decodes their media off the render thread, at the decode size of that frame (I-REN-8).
        preloadsLaterMedia = animated
        unknownComponents = composed.unknownComponents
        sdfGaps = composed.sdfGaps
        prewarmPipelines(for: document, composed: composed)
    }

    /// Formats a pass without a target key can draw into: a texture of the render format (offscreen, export) or a view drawable.
    private var destinationFormats: [MTLPixelFormat] { [context.rttPixelFormat, context.previewPixelFormat] }
    private let prewarmQueue = DispatchQueue(label: "LumenEngine.pipelinePrewarm", qos: .userInitiated)

    /// Starts the compile of the pipelines the scene needs, off the render thread (I-REN-12). The pipelines of the first
    /// composition start now. An animated scene also composes the moments of `warmupTimes` in the background, because a layer
    /// or an effect that a timeline turns on later needs pipelines that the first composition does not have.
    private func prewarmPipelines(for document: SceneDocument, composed: CompositionIR) {
        let pipelines = context.pipelines
        let rtt = context.rttPixelFormat
        let destinations = destinationFormats
        pipelines.prewarm(composed.pipelineKeys(rttFormat: rtt, destinationFormats: destinations))
        guard animated else { return }
        let tone = appliesSceneToneMap
        prewarmQueue.async {
            for moment in TimelineEvaluator.warmupTimes(document) {
                let evaluated = TimelineEvaluator.evaluate(document, at: moment)
                guard let later = try? SceneComposer.compose(evaluated, appliesToneMap: tone) else { continue }
                pipelines.prewarm(later.pipelineKeys(rttFormat: rtt, destinationFormats: destinations))
            }
        }
    }

    /// Blocks until the compiles that the last scene change started have finished (tests).
    func waitForPrewarm() {
        prewarmQueue.sync {}
        context.pipelines.waitForPrewarm()
    }

    /// The analysis that drives audio-reactive tracks and `AudioSpectrum` layers. nil = silence.
    public private(set) var audioAnalysis: AudioAnalysis?

    /// Sets the audio analysis the host computed for this scene's sound.
    /// - Ensures: the next frame evaluates the timeline with this analysis and fills every `AudioSpectrum`
    ///   draw with `analysis.frame(at: time)`; frame reuse is cleared.
    public func setAudioAnalysis(_ analysis: AudioAnalysis?) {
        audioAnalysis = analysis
        resetFrameReuse()
    }

    public func setScene(json: Data) throws {
        try setScene(SceneDocument.decode(json: json))
    }

    /// Replaces the scene with an edited version of the scene and keeps the per-pass cache where it can.
    /// - Requires: any valid scene JSON; the result equals `setScene(json:)` for every input (a node rename, a canvas size change, a
    ///   removed node, another scene). Reuse of the per-pass cache is an optimisation that applies when the composed passes match.
    /// - Ensures: the next `render` gives exactly the pixels that `setScene(json:)` followed by `render` gives at the
    ///   same time (I-REN-11); a pass whose inputs did not change is not run again (`planFrame` reuse), so an edit to
    ///   one node costs the passes that depend on it.
    /// - Ensures: the clock is kept. Simulation state is kept only where the simulation's inputs did not change;
    ///   where that cannot be proven, this call does what `setScene(json:)` does.
    /// - Throws: as `setScene(json:)`.
    public func updateScene(json: Data) throws {
        let edited = try SceneDocument.decode(json: json)
        let document = assetDirectory.map { edited.resolvingFiles(in: $0) } ?? edited
        let composed = try SceneComposer.compose(document, appliesToneMap: appliesSceneToneMap)
        // `setScene` resets the executor so that a new scene starts from empty simulation state and a full draw. The draw
        // is safe to skip: `planFrame` reuses a step only when its call equals the last frame's and nothing it reads
        // changed, and it drops the cache when the target size, the pixel scale or the design height changes. The
        // simulation state is not safe to keep: `setScene` would clear it, so a kept state could give other pixels.
        // Where a simulation exists, or the canvas changed, do what `setScene` does.
        let keeps = !executor.holdsSimulationState && !Self.containsSimulation(document.root) && self.document?.canvas == document.canvas
        adopt(document, composed: composed, resetsExecutor: !keeps)
    }

    /// True when a node of the tree is a simulation component (`SimulationHistory.catalog`).
    private static func containsSimulation(_ node: SceneNode) -> Bool {
        if SimulationHistory.catalog[node.type] != nil { return true }
        return (node.children ?? []).contains(where: containsSimulation) || (node.filters ?? []).contains(where: containsSimulation)
    }

    /// Load a scene file: decode it, use `assetDirectory` for its bare file names, set the render size
    /// to the canvas, and set the clock to the scene's `meta.defaultTime` (a still) or 0.
    /// Returns the decoded document, so the host can read `meta` and `canvas`.
    /// - Throws: `LumenEngineError.scene` for a file that is not schema version 1 (I-SCN-1).
    @discardableResult
    public func setScene(contentsOf url: URL, assetDirectory: URL? = nil) throws -> SceneDocument {
        let document = try SceneDocument.decode(json: Data(contentsOf: url))
        self.assetDirectory = assetDirectory
        try setScene(document)
        if let width = document.canvas?.width, let height = document.canvas?.height, width > 0, height > 0 {
            setRenderSize(RenderSize(width: width, height: height))
        }
        setTime(document.renderKind == .still ? document.defaultTime : 0)
        return document
    }

    /// Moments to draw once before a live run (time 0 and the middle of each cross fade). Drawing the scene there,
    /// with `waitsForMedia` on, puts every photo on the GPU, builds every pipeline and makes the textures of the
    /// busiest frame, so the first live frames cost what the later ones do. Draw them in the target format of the
    /// live view, then call `resetFrameReuse()` and put the clock back.
    public var warmupMoments: [Double] {
        document.map { TimelineEvaluator.warmupTimes($0) } ?? [0]
    }

    /// Forget which steps the last frame kept, so the next frame draws all of them. A warm-up that jumped through
    /// time calls it, and so does a host that changes the output between frames.
    public func resetFrameReuse() {
        executor.invalidateStepCache()
        evaluatedDocument = nil
        evaluatedIR = nil
    }

    /// Frees what the last renders kept: the per-pass textures and the step cache. The scene, its clock and its photos are
    /// not touched. A host calls it when a renderer goes idle (a pooled renderer after a job).
    /// - Ensures: the next render is a full render (no step is reused) and its pixels equal what the render would have given
    ///   without the call.
    public func releaseIdle() {
        executor.releaseIdle()
        evaluatedDocument = nil
        evaluatedIR = nil
    }

    public func setRenderSize(_ size: RenderSize) {
        self.size = size
    }

    public func setTime(_ seconds: Double) {
        time = seconds
    }

    /// The clock in seconds. `setTime` and `advanceTime` write it.
    public var timeSeconds: Double { time }

    /// Move the clock forward. An armed loop wraps so the end meets the start.
    public func advanceTime(by delta: Double) {
        time += delta
        guard let loop, loop.duration > 0 else { return }
        time = time.truncatingRemainder(dividingBy: loop.duration)
        if time < 0 { time += loop.duration }
    }

    /// One realtime frame. Time moves by `delta`, then the frame is drawn into the drawable.
    public func renderFrame(to drawable: CAMetalDrawable, delta: Double) throws {
        advanceTime(by: delta)
        try render(to: .drawable(drawable))
    }

    /// Draw one frame into the destination. The destination pixel size is the render size.
    /// - Ensures: the pixels depend only on scene, props, time, and size (I-REN-4); a `.texture` target holds
    ///   linear Display P3 (I-REN-1); `mediaWarnings` lists each photo or field that is still missing.
    ///   A GPU error of a frame from `encode(to:in:)` is thrown here once.
    public func render(to target: RenderDestination) throws {
        let composeStart = Date()
        guard let ir = try frameIR() else {
            throw LumenEngineError.scene("Call setScene before render.")
        }
        lastComposeMs = Date().timeIntervalSince(composeStart) * 1000
        let texture: MTLTexture
        let present: MTLDrawable?
        switch target {
        case .texture(let value):
            texture = value
            present = nil
        case .drawable(let drawable):
            texture = drawable.texture
            present = drawable
        }
        prepareFrame(for: texture)
        mediaWarnings = try executor.render(ir: ir, time: Float(time), target: texture, present: present)
        finishFrame(of: texture)
    }

    /// The queue that `render` uses and that holds the photo uploads of this renderer. A host that calls
    /// `encode(to:in:)` makes its command buffers here, so the frames and the uploads keep their order.
    public var commandQueue: any MTLCommandQueue { context.commandQueue }

    /// Encodes one frame of the current scene into `commandBuffer`, ending with `target` written. The caller commits
    /// the buffer and decides whether to wait. Frames encoded into buffers of one queue keep their order.
    /// - Requires: `commandBuffer` belongs to a queue of the renderer's device (`commandQueue` is the cheapest: a buffer
    ///   of another queue makes this call wait once for the uploads on `commandQueue`); `target` is a render target on
    ///   that device. The buffer is not committed yet, and the frames in flight stay within what the host's textures allow.
    /// - Ensures: media that the frame needs is resolved before encoding (same rules and `mediaWarnings` as `render`);
    ///   the GPU time of the frame is recorded when the buffer completes (`lastFrameMilliseconds`); a GPU error appears
    ///   in the next `render` or `encode` call or in the buffer's own `error`.
    public func encode(to target: any MTLTexture, in commandBuffer: any MTLCommandBuffer) throws {
        let composeStart = Date()
        guard let ir = try frameIR() else {
            throw LumenEngineError.scene("Call setScene before encode.")
        }
        lastComposeMs = Date().timeIntervalSince(composeStart) * 1000
        prepareFrame(for: target)
        mediaWarnings = try executor.encode(ir: ir, time: Float(time), target: target, commandBuffer: commandBuffer)
        finishFrame(of: target)
    }

    /// What `render` and `encode` set before a frame.
    private func prepareFrame(for texture: MTLTexture) {
        executor.sourceImageMaxEdge = sourceImageMaxEdge
        if preloadsLaterMedia, let root = document?.root {
            // Here, not in `setScene`: only now is the frame size known. A preload at another size fills a cache
            // entry that no frame reads (before, every photo of an animated scene was also decoded at full size).
            preloadsLaterMedia = false
            let edge = MediaDecodeSize.maxEdge(requested: sourceImageMaxEdge, canvasLongEdge: max(texture.width, texture.height))
            Self.preloadMedia(in: root, maxEdge: edge)
        }
        executor.designHeight = Float(document?.canvas?.height ?? 0)
        executor.waitsForMedia = waitsForMedia
    }

    /// What `render` and `encode` do after a frame.
    private func finishFrame(of texture: MTLTexture) {
        lastFrameReady = !executor.frameMediaPending
        size = RenderSize(width: texture.width, height: texture.height)
        prefetchNextSecond(width: texture.width, height: texture.height)
    }

    /// The IR for the current time. A static scene uses the IR from `setScene`. An animated scene
    /// evaluates its timeline at `time` and recomposes; simulations are not reset, and textures and
    /// media stay cached by key, so only the uniforms change between frames.
    private func frameIR() throws -> CompositionIR? {
        guard let base = try baseIR() else { return nil }
        return SceneComposer.withAudio(base, analysis: audioAnalysis, time: time)
    }

    /// Scene compositions so far (tests): a frame that only changes audio bands must not add one.
    private(set) var composeCount = 0

    private func baseIR() throws -> CompositionIR? {
        guard animated, let document else { return ir }
        let composeStart = Date()
        let evaluated = TimelineEvaluator.evaluate(document, at: time, audio: audioAnalysis)
        if let evaluatedIR, evaluated == evaluatedDocument { return evaluatedIR }
        let composed = try SceneComposer.compose(evaluated, appliesToneMap: appliesSceneToneMap)
        composeCount += 1
        if PassExecutor.profileMode != nil {
            FileHandle.standardError.write(Data(String(format: "%7.2f ms  timeline + compose (CPU)\n", Date().timeIntervalSince(composeStart) * 1000).utf8))
        }
        evaluatedDocument = evaluated
        evaluatedIR = composed
        return composed
    }

    private var hasClock = false
    /// True from `setScene` of an animated scene until the first `render` starts the background decode.
    private var preloadsLaterMedia = false
    private var prefetchedSecond = Int.min

    /// A countdown text changes its picture every second, and rasterizing it takes a few milliseconds. Once a
    /// second, compose the scene for a second ahead and let the executor raster the new text in the background.
    private func prefetchNextSecond(width: Int, height: Int) {
        guard hasClock, !waitsForMedia, let document else { return }
        let second = Int(time.rounded(.down))
        guard second != prefetchedSecond else { return }
        prefetchedSecond = second
        let ahead = TimelineEvaluator.evaluate(document, at: time + 1)
        if let composed = try? SceneComposer.compose(ahead, appliesToneMap: appliesSceneToneMap) {
            executor.prefetchMedia(composed.media, width: width, height: height)
        }
    }

    /// Render-target use of the last frame (tests and diagnostics): textures that exist, the most in use at
    /// once, and how many the frame had to create.
    var renderTargetStats: (existing: Int, peak: Int, created: Int) {
        (executor.pool.renderTargetCount, executor.pool.peakTargets, executor.pool.createdTargets)
    }

    /// Allocate an `rgba16Float` texture at `size` and draw one frame into it.
    public func renderOffscreen(size: RenderSize) throws -> MTLTexture {
        guard size.width > 0, size.height > 0 else {
            throw LumenEngineError.invalidSize(size.width, size.height)
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: context.rttPixelFormat,
            width: size.width,
            height: size.height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        if let offscreen, offscreen.width == size.width, offscreen.height == size.height {
            try render(to: .texture(offscreen))
            return offscreen
        }
        guard let texture = context.device.makeTexture(descriptor: descriptor) else {
            throw LumenEngineError.commandBuffer("Offscreen texture \(size.width)x\(size.height) was not created.")
        }
        texture.label = "LumenEngine.offscreen.\(size.width)x\(size.height)"
        offscreen = texture
        try render(to: .texture(texture))
        return texture
    }

    /// The asset folder of the scene to render: `Fonts/`, `Shapes/`, `Photos/`. Bare file names in the
    /// scene, such as `46.svg` or `alpine-cliff-lake.jpg`, and the scene's font files are found there.
    /// An `.svg` Glass shape is read as its outline (I-VEC-LIVE) when the scene loads; a `.bin` shape is a sampled field.
    /// Set it before `setScene`.
    public var assetDirectory: URL?

    /// Decode every photo and shape field in a node tree on a background queue.
    static func preloadMedia(in root: SceneNode, maxEdge: Int) {
        var images: [String] = []
        var fields: [String] = []
        var vectors: [String] = []
        func walk(_ node: SceneNode) {
            if node.type == "ImageTexture", case .string(let url) = node.props?["url"], !url.isEmpty { images.append(url) }
            if case .string(let url) = node.props?["shapeSdfUrl"], !url.isEmpty {
                if url.lowercased().hasSuffix(".svg") { vectors.append(url) } else { fields.append(url) }
            } else if case .object(let shape)? = node.props?["shape"], case .string(let url)? = shape["svgUrl"], !url.isEmpty {
                vectors.append(url)
            }
            node.children?.forEach(walk)
            node.filters?.forEach(walk)
        }
        walk(root)
        guard !images.isEmpty || !fields.isEmpty || !vectors.isEmpty else { return }
        let imageURLs = Set(images), fieldURLs = Set(fields), vectorURLs = Set(vectors)
        DispatchQueue.global(qos: .utility).async {
            MediaByteCache.shared.preloadImages(urlStrings: Array(imageURLs), maxEdge: maxEdge)
            for url in fieldURLs { MediaByteCache.shared.preloadSDF(urlString: url) }
            for url in vectorURLs { MediaByteCache.shared.preloadVector(urlString: url) }
        }
    }

    /// Decode the scene photos and shape fields into the shared media cache before the first frame at
    /// `renderSize`, with the decode size that frame uses (I-REN-8).
    /// - Requires: `renderSize.width > 0 && renderSize.height > 0`.
    /// - Ensures: a first `render` at `renderSize` with `sourceImageMaxEdge` 0 decodes no photo of the
    ///   first IR again. Photos decode concurrently; the call returns when all are in the cache.
    public static func preloadSceneMedia(document: SceneDocument, assetDirectory: URL? = nil, renderSize: RenderSize) {
        precondition(renderSize.width > 0 && renderSize.height > 0, "preload needs a render size")
        let document = assetDirectory.map { document.resolvingFiles(in: $0) } ?? document
        guard let composed = try? SceneComposer.compose(document) else { return }
        let maxEdge = MediaDecodeSize.maxEdge(requested: 0, canvasLongEdge: max(renderSize.width, renderSize.height))
        var images: [String] = [], fields: [String] = [], vectors: [String] = []
        for job in composed.media {
            switch job {
            case .image(_, let url) where !url.isEmpty: images.append(url)
            case .sdf(_, let url) where !url.isEmpty: fields.append(url)
            case .vector(_, let url) where !url.isEmpty: vectors.append(url)
            default: break
            }
        }
        MediaByteCache.shared.preloadImages(urlStrings: images, maxEdge: maxEdge)
        Set(fields).forEach { MediaByteCache.shared.preloadSDF(urlString: $0) }
        Set(vectors).forEach { MediaByteCache.shared.preloadVector(urlString: $0) }
    }

    /// Decode the scene photos and shape fields into the shared media cache before the first frame.
    /// `assetDirectory` resolves the scene's bare file names.
    public static func preloadSceneMedia(document: SceneDocument, assetDirectory: URL? = nil) {
        let document = assetDirectory.map { document.resolvingFiles(in: $0) } ?? document
        guard let composed = try? SceneComposer.compose(document) else { return }
        for job in composed.media {
            switch job {
            case .image(_, let url) where !url.isEmpty:
                MediaByteCache.shared.preloadImage(urlString: url, maxEdge: 0)
            case .sdf(_, let url) where !url.isEmpty:
                MediaByteCache.shared.preloadSDF(urlString: url)
            case .vector(_, let url) where !url.isEmpty:
                MediaByteCache.shared.preloadVector(urlString: url)
            default:
                break
            }
        }
    }

    public func readLinearPixels(from texture: MTLTexture) throws -> FrameReadback {
        try executor.readLinearPixels(from: texture)
    }

    public static var componentCatalog: [ComponentRecord] {
        ComponentRegistry.records
    }

    /// True when the component samples a child. The parity harness uses it to add a child.
    public static func componentReadsChild(_ type: String) -> Bool {
        SceneComposer.readsChild(type: type)
    }

    /// Shader names from the original library, in alphabetical order.
    public static func listShaders() -> [String] {
        ShaderCatalog.names
    }

    /// Prop names and defaults from that shader's `index.ts`.
    public static func listParameters(shader: String) -> [ShaderParameter] {
        ShaderCatalog.parameters(for: shader)
    }

    /// Change one prop on a live scene. Pass `nil` to write the root node.
    /// - Ensures: the next frame uses the new value; the scene file does not change.
    /// - Throws: `LumenEngineError.scene` if no scene is loaded or `nodeID` is unknown.
    public func setParameter(_ name: String, value: JSONValue, nodeID: String? = nil) throws {
        guard var document else {
            throw LumenEngineError.scene("Call setScene before setParameter.")
        }
        guard Self.writeParameter(&document.root, name: name, value: value, nodeID: nodeID) else {
            let target = nodeID ?? "root"
            throw LumenEngineError.scene("Node \(target) was not found.")
        }
        let saved = time
        try setScene(document)
        time = saved
    }

    /// Arm a seamless loop. Frame 0 is time 0. The next index after the last frame is 0.
    /// - Ensures: the render size becomes `spec.size` and the clock 0; frame `i` of `renderNextLoopFrame` shows
    ///   time `i / spec.fps` (I-EXP-1).
    public func beginLoop(_ spec: LoopSpec) {
        loop = spec
        loopIndex = 0
        setRenderSize(spec.size)
        setTime(0)
    }

    /// The armed loop, if `beginLoop` has run.
    public var activeLoop: LoopSpec? { loop }

    /// Draw the next loop frame into an offscreen texture and advance the index.
    public func renderNextLoopFrame() throws -> RenderedLoopFrame {
        guard let loop else {
            throw LumenEngineError.scene("Call beginLoop before renderNextLoopFrame.")
        }
        let count = loop.frameCount
        let index = loopIndex % count
        let seconds = (count <= 1 || loop.duration <= 0) ? 0 : Double(index) / loop.fps
        setTime(seconds)
        setRenderSize(loop.size)
        let texture = try renderOffscreen(size: loop.size)
        loopIndex = (index + 1) % count
        return RenderedLoopFrame(index: index, time: seconds, size: loop.size, texture: texture)
    }

    private static func writeParameter(
        _ node: inout SceneNode,
        name: String,
        value: JSONValue,
        nodeID: String?
    ) -> Bool {
        if nodeID == nil || node.id == nodeID {
            var props = node.props ?? [:]
            props[name] = value
            node.props = props
            return true
        }
        if var filters = node.filters {
            for index in filters.indices where writeParameter(&filters[index], name: name, value: value, nodeID: nodeID) {
                node.filters = filters
                return true
            }
        }
        guard var children = node.children else { return false }
        for index in children.indices {
            if writeParameter(&children[index], name: name, value: value, nodeID: nodeID) {
                node.children = children
                return true
            }
        }
        return false
    }
}
