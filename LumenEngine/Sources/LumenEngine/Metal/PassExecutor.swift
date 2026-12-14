import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Metal
import Synchronization
import simd

/// WebGPU bind groups (gpu/passManager.ts header) mapped onto Metal argument slots.
///
/// - group 0 uniforms: `constant ShaderUniforms& u [[buffer(0)]]`, 112 bytes. A shader that needs
///   more floats gets an extra float4 block at `[[buffer(1)]]` (group 0, binding 1).
/// - group 1 textures: `[[texture(n)]]`, only the keys this pass reads, in read order. A pass
///   never binds its own target.
/// - group 2 samplers: `[[sampler(0)]]` linear clamp. Nearest and repeat exist on MetalContext.
/// - group 3 external/media: image and text textures take the same `[[texture(n)]]` slots.
enum BindSlot: Equatable {
    case uniforms
    case extendedUniforms
    case texture(Int)
    case linearClamp
    case media(Int)

    var index: Int {
        switch self {
        case .uniforms: return 0
        case .extendedUniforms: return 1
        case .texture(let slot), .media(let slot): return slot
        case .linearClamp: return 0
        }
    }
}

/// Everything one fullscreen draw binds. `bindFragmentResources` is the only bind path.
struct FragmentResources {
    var uniforms: Data
    var extended: [SIMD4<Float>] = []
    var textures: [(slot: BindSlot, texture: MTLTexture)] = []
    /// The outline of a vector Glass (I-VEC-LIVE): `OutlineInfo` bytes at buffer 2, then the cells and
    /// their segments at buffers 3 and 4 (`fragment_Glass` with `kGlassVectorShape`).
    var vector: VectorShapeBuffers?
}

/// `BloomChainParams` in Shaders.metal (16 bytes).
private struct BloomChainParams {
    var threshold: Float
    var knee: Float
    var scatter: Float
    var karis: Float
}

/// `InkOffsetParams` in Shaders.metal (32 bytes).
private struct InkOffsetParams {
    var weight: Float
    var roughness: Float
    var roughnessScale: Float
    var pixelScale: Float
    var seed: Float
    var softness: Float
    var grainEdge: Float = 0
    var grainSize: Float = 1
}

/// `InkBlurParams` in Shaders.metal (32 bytes).
private struct InkBlurParams {
    var sigma: Float
    var horizontal: Float
    var pad0: Float = 0
    var pad1: Float = 0
    /// (x0, y0, x1, y1) in pixels; x1 <= x0 means the whole texture.
    var box = SIMD4<Float>(0, 0, 0, 0)
}

/// The kernel params block in Shaders.metal (`BlurKitParams`, 48 bytes).
private struct BlurKitParams {
    var inputWidth: Float = 0
    var inputHeight: Float = 0
    var computeWidth: Float = 0
    var computeHeight: Float = 0
    var radius: Float = 0
    var jitter: Float = 0
    var scaleY: Float = 1
    var threshold: Float = 0
    var activeHalf: Int32 = 0
    var stride: Float = 1
    var pad1: Int32 = 0
    var pad2: Int32 = 0
}

/// Executes a composition: compute blur, then RTT passes from leaves to root, then the final pass.
/// A pass never samples the texture it writes.
final class PassExecutor {
    let context: MetalContext
    let pool: TexturePool
    private let pipelines: PipelineCache
    private static let maxFramesInFlight = 3
    private let framesInFlight = DispatchSemaphore(value: PassExecutor.maxFramesInFlight)
    private var mediaWarnings: [String] = []
    /// Lives across frames. `ShaderRenderer.setScene` resets it.
    let simulations = SimulationHistory()
    private var historyKernels: [String: MTLComputePipelineState] = [:]
    private var missingHistoryKernels: Set<String> = []
    /// Zero keeps the photo file size. A positive value keeps a shorter thumbnail.
    var sourceImageMaxEdge = 0
    /// The scene's canvas height in pixels (0 = unknown). The render target may be larger or smaller: export size,
    /// supersampling, a small preview.
    var designHeight: Float = 0
    /// Render pixels per canvas pixel for this frame (1 when the canvas size is unknown). Effects measured in
    /// pixels (grain cells, blur radii, shadow blur, kernel taps) multiply by it, so a 4K or supersampled export
    /// shows the same picture as the canvas-size render, only sharper.
    private(set) var pixelScale: Float = 1
    private var canvasLongEdge = 0
    /// Decode size for photos: the caller's `sourceImageMaxEdge`, or (0) 1.1x the canvas long edge rounded up
    /// to 256 px. A photo is never shown above the canvas size times the layer's zoom, and a reduced decode
    /// is much cheaper than a full one (JPEG scaling in ImageIO).
    private var effectiveMaxEdge: Int {
        MediaDecodeSize.maxEdge(requested: sourceImageMaxEdge, canvasLongEdge: canvasLongEdge)
    }
    /// The live view stays responsive while a photo decodes. Export and previews wait.
    var waitsForMedia = true
    /// True when this frame substituted a placeholder for a photo or shape field.
    private(set) var frameMediaPending = false
    /// Background photo and raster uploads. The only part of the executor that leaves the render thread (I-REN-6).
    /// The textures themselves live in `context.mediaTextures`, shared with every renderer on the device.
    private let uploads: MediaUploads
    private var cachedFields: [String: String] = [:]
    private var filmLUT: MTLTexture?
    private var clearPixel: MTLTexture?
    private var emptySDF: MTLTexture?

    init(context: MetalContext) {
        self.context = context
        self.pool = TexturePool(context: context)
        self.pipelines = context.pipelines
        self.uploads = MediaUploads(context: context)
    }

    func resetSimulations() {
        simulations.reset()
        invalidateStepCache()
    }

    /// True when a simulation has state that a scene change would clear (`ShaderRenderer.updateScene` keeps the step cache only without it).
    var holdsSimulationState: Bool { !simulations.keys.isEmpty }

    // MARK: - Step reuse between frames
    //
    // A live scene recomposes every frame, but most steps come out the same: the text layers, the photo group
    // between two fades, the blurs under the glass. A step is reused when its call equals last frame's, nothing
    // it reads changed, and it does not depend on the clock. Its texture then stays bound (render targets) or
    // is kept by key (compute targets), and the step and the steps only it needed are not encoded.

    /// False draws every step every frame (`SHADER_NO_STEP_CACHE=1` sets it too). Tests compare both.
    var stepCacheEnabled = ProcessInfo.processInfo.environment["SHADER_NO_STEP_CACHE"] == nil
    /// What the last frame executed or kept, by target key.
    private var previousStepByTarget: [String: IRStep] = [:]
    /// The demand box (`demandBoxes`) each recorded step was drawn with, by target key.
    private var previousDemandBox: [String: PixelBox] = [:]
    /// Steps of the last frame that had a demand box (tests).
    private(set) var lastFrameDemandBoxes = 0
    private var previousMedia: [String: ObjectIdentifier] = [:]
    /// Holds the textures of `previousMedia`, so a freed texture cannot give its identity to a new one (a scene edit replaces a raster under the same key).
    private var previousMediaTextures: [AnyObject] = []
    /// The outline buffers of the vector Glass draws of this frame, by media key (`MediaJob.vector`). A step whose draw names
    /// one is dirty when the buffers change, as for a media texture (`previousMedia`, `trackedKeys`).
    private var vectorShapes: [String: VectorShapeBuffers] = [:]
    /// How many vector shapes of the last frame had their real outline (not the placeholder). Tests read it.
    private(set) var lastFrameVectorShapes = 0
    /// Keys whose texture holds last frame's result: retained render targets and finished compute targets.
    private var validKeys: Set<String> = []
    /// Whether the step that wrote each key was dirty in the last frame.
    private var wasDirty: [String: Bool] = [:]
    private var stepCacheShape = ""
    /// Steps skipped and executed in the last frame (diagnostics and tests).
    private(set) var lastFrameExecutedSteps = 0
    private(set) var lastFrameSkippedSteps = 0
    /// CPU and GPU milliseconds of the last frame: media, encode, GPU (offscreen frames only; a live frame is not waited for).
    /// The GPU time of a frame from `encode` arrives when its buffer completes, so it can lag the media and encode times.
    var lastFrameMs: (media: Double, encode: Double, gpu: Double) { completion.stats.withLock { $0 } }
    /// What the completion handler of an encoded buffer writes, read from the render thread (I-REN-6: the handler runs on a Metal thread).
    private final class Completion: Sendable {
        let stats = Mutex<(media: Double, encode: Double, gpu: Double)>((0, 0, 0))
        let error = Mutex<(any Error)?>(nil)
    }
    private let completion = Completion()

    /// A box of target pixels (x0, y0 inclusive; x1, y1 exclusive) outside which a texture is empty.
    struct PixelBox: Equatable {
        var x0: Int, y0: Int, x1: Int, y1: Int
        func union(_ other: PixelBox) -> PixelBox { PixelBox(x0: min(x0, other.x0), y0: min(y0, other.y0), x1: max(x1, other.x1), y1: max(y1, other.y1)) }
        func expanded(_ amount: Int, width: Int, height: Int) -> PixelBox {
            PixelBox(x0: max(x0 - amount, 0), y0: max(y0 - amount, 0), x1: min(x1 + amount, width), y1: min(y1 + amount, height))
        }
        func covers(width: Int, height: Int) -> Bool { x0 <= 0 && y0 <= 0 && x1 >= width && y1 >= height }
    }

    /// Fragments built without the features a draw does not use (`FragmentVariant`, I-REN-14). False builds them with every
    /// feature (`SHADER_NO_VARIANTS=1` sets it too). Tests compare both.
    var variantsEnabled = ProcessInfo.processInfo.environment["SHADER_NO_VARIANTS"] == nil
    /// Passes of a text layer draw only inside the box its glyphs can reach, and a pass that only a transform reads draws only the
    /// box the transform samples (`demandBoxes`) (`SHADER_NO_REGIONS=1` turns both off).
    var regionsEnabled = ProcessInfo.processInfo.environment["SHADER_NO_REGIONS"] == nil
    /// Box of each text raster of this frame, by media key, and the boxes already measured (by raster identity).
    private var textBoxByKey: [String: PixelBox] = [:]
    private var textBoxCache: [String: PixelBox?] = [:]

    /// Frees the per-pass textures (render targets, compute targets, mip copies) and forgets the step cache. The photo textures
    /// stay. The next frame draws every step again, with the same pixels.
    func releaseIdle() {
        invalidateStepCache()
        pool.releaseTargets()
    }

    func invalidateStepCache() {
        previousStepByTarget = [:]
        previousDemandBox = [:]
        previousMedia = [:]
        previousMediaTextures = []
        validKeys = []
        wasDirty = [:]
        stepCacheShape = ""
    }

    private static let alwaysTimeEntries: Set<String> = [
        "fragment_Watercolor", "fragment_WaveWarp", "fragment_Warp", "fragment_AnalogSignal", "fragment_VHSTape",
    ]

    /// True when the step's picture can change with the clock alone.
    private func dependsOnClock(_ step: IRStep) -> Bool {
        guard case .draw(let call) = step else { return false }
        if Self.alwaysTimeEntries.contains(call.entry) { return true }
        if SimulationHistory.catalog[call.component] != nil { return true }
        switch call.entry {
        case "fragment_FilmGrain": return call.uniforms.p0.z > 0
        case "fragment_TextTexture": return call.uniforms.p2.y > 0.5
        case "fragment_FilmStock": return call.uniforms.p0.w != 0
        case "fragment_Bloom": return call.uniforms.p1.z > 0
        case "fragment_CRT": return call.uniforms.p3.x > 0 && call.uniforms.p3.y != 0
        default: return false
        }
    }

    /// What a step reads that can change between frames without its call changing: its inputs, and the outline buffers of a
    /// vector Glass draw.
    private func trackedKeys(_ step: IRStep) -> [String] {
        guard case .draw(let call) = step, let key = call.vectorKey else { return step.reads }
        return step.reads + [key]
    }

    /// The media object under `key` (a photo, a raster, a compute texture, or outline buffers), kept alive by the step cache so
    /// that a freed object cannot give its identity to a new one.
    private func heldMedia(_ key: String) -> AnyObject? {
        (pool.mediaTexture(key: key) ?? pool.computeTexture(key: key)) as AnyObject? ?? vectorShapes[key]
    }

    /// Texture keys a step writes (the halo field writes two).
    private func writtenKeys(_ step: IRStep) -> [String] {
        if case .haloField(let call) = step { return [call.coreKey, call.glowKey] }
        return step.target.map { [$0] } ?? []
    }

    /// True when the step writes a compute texture or a pinned cached field: those stay bound by key.
    private func writesPersistentTexture(_ step: IRStep) -> Bool {
        switch step {
        case .draw(let call): return call.cacheKey != nil
        case .blend: return false
        default: return true
        }
    }

    /// Decides which steps to encode. `run[i]` is false for a step whose last result is reused. `retain` lists the
    /// render targets that stay bound after this frame.
    private func planFrame(_ steps: [IRStep], target: MTLTexture) -> (run: [Bool], retain: Set<String>, boxes: [PixelBox?]) {
        let (boxes, demand) = frameBoxes(steps, target: target)
        let everything = [Bool](repeating: true, count: steps.count)
        guard stepCacheEnabled else {
            invalidateStepCache()
            return (everything, [], boxes)
        }
        let shape = "\(target.width)x\(target.height)|\(pixelScale)|\(designHeight)"
        if shape != stepCacheShape {
            invalidateStepCache()
            stepCacheShape = shape
        }
        var producer: [String: Int] = [:]
        for (index, step) in steps.enumerated() {
            for key in writtenKeys(step) {
                if producer[key] != nil { invalidateStepCache(); return (everything, [], boxes) }
                producer[key] = index
            }
        }
        var media: [String: ObjectIdentifier] = [:]
        var mediaTextures: [AnyObject] = []
        for step in steps {
            for key in trackedKeys(step) where producer[key] == nil {
                if let held = heldMedia(key) {
                    media[key] = ObjectIdentifier(held)
                    mediaTextures.append(held)
                }
            }
        }
        // Dirty: the step's result differs from last frame's.
        var dirty = [Bool](repeating: true, count: steps.count)
        for (index, step) in steps.enumerated() {
            // A demand box that moved leaves pixels outside the old box unfilled, so the step draws again.
            guard let key = step.target, !dependsOnClock(step), previousStepByTarget[key] == step, previousDemandBox[key] == demand[index] else {
                if ProcessInfo.processInfo.environment["SHADER_STEP_DEBUG"] != nil, index < 30 {
                    let why = step.target == nil ? "destination" : dependsOnClock(step) ? "clock" : previousStepByTarget[step.target!] == nil ? "no previous" : "call changed"
                    FileHandle.standardError.write(Data("  dirty[\(index)] \(why)\n".utf8))
                }
                continue
            }
            var changed = false
            for read in trackedKeys(step) {
                if let source = producer[read] {
                    if dirty[source] { changed = true; break }
                } else if media[read] != previousMedia[read] {
                    changed = true
                    break
                }
            }
            dirty[index] = changed
        }
        // Needed: reachable from a step that draws to the destination, minus clean steps whose result is bound.
        var needed = [Bool](repeating: false, count: steps.count)
        var retain: Set<String> = []
        for index in stride(from: steps.count - 1, through: 0, by: -1) {
            let step = steps[index]
            if step.target == nil || isStateful(step) { needed[index] = true }
            guard needed[index] else { continue }
            for read in step.reads {
                guard let source = producer[read] else { continue }
                // Keep the result for the next frame when it will probably be the same then: the step is clean now,
                // or it changed now for the first time in a while (a clock text that turned over). A step that
                // changed in the last frame too changes all the time (a tilting glass), so keeping it would waste memory.
                if dirty[index], !writesPersistentTexture(steps[source]), !dirty[source] || wasDirty[read] == false {
                    retain.insert(read)
                }
                if dirty[source] || !validKeys.contains(read) { needed[source] = true }
            }
        }
        // A clean step that runs only to refill a lost texture still retains nothing it does not feed to a dirty step.
        previousStepByTarget = [:]
        var valid: Set<String> = retain
        for (index, step) in steps.enumerated() {
            guard let key = step.target else { continue }
            // A clean step that was not drawn keeps its record: its result is what it was when it was last drawn.
            if needed[index] || !dirty[index] {
                previousStepByTarget[key] = step
                previousDemandBox[key] = demand[index]
                if writesPersistentTexture(step), needed[index] || validKeys.contains(key) { valid.formUnion(writtenKeys(step)) }
            }
        }
        previousMedia = media
        previousMediaTextures = mediaTextures
        validKeys = valid
        wasDirty = [:]
        for (index, step) in steps.enumerated() { if let key = step.target { wasDirty[key] = dirty[index] } }
        if ProcessInfo.processInfo.environment["SHADER_STEP_DEBUG"] != nil {
            for (index, step) in steps.enumerated() {
                let label: String
                switch step {
                case .draw(let call): label = "draw \(call.entry) \(call.nodeID)"
                case .blend(let call): label = "blend \(call.label)"
                case .bloom(let call): label = "bloom \(call.label)"
                case .bloomChain(let call): label = "bloomChain \(call.label)"
                case .inkField(let call): label = "inkField \(call.label)"
                case .haloField(let call): label = "haloField \(call.label)"
                }
                FileHandle.standardError.write(Data("\(needed[index] ? "RUN " : "skip") \(dirty[index] ? "dirty" : "clean") \(label)\n".utf8))
            }
            FileHandle.standardError.write(Data("----\n".utf8))
        }
        return (needed, retain, boxes)
    }

    /// For each step, the box its result can be non-empty in, or nil when it can fill the target. Text rasters give
    /// the first boxes; the passes that only copy, add grain or blur by a known reach carry them on. Anything else
    /// resets to nil, so a box is only ever a promise that the pass would have drawn nothing outside it.
    private func regionBoxes(_ steps: [IRStep], width: Int, height: Int) -> [PixelBox?] {
        var boxOfKey: [String: PixelBox] = [:]
        var result = [PixelBox?](repeating: nil, count: steps.count)
        let longEdge = max(width, height)
        func merged(_ keys: [String]) -> PixelBox? {
            var box: PixelBox?
            for key in keys {
                guard let other = boxOfKey[key] ?? textBoxByKey[key] else { return nil }
                box = box.map { $0.union(other) } ?? other
            }
            return box
        }
        for (index, step) in steps.enumerated() {
            var box: PixelBox?
            switch step {
            case .draw(let call):
                switch call.entry {
                case "fragment_Image":
                    if call.reads.count == 1, let found = textBoxByKey[call.reads[0]] { box = found }
                case "fragment_TextTexture":
                    if call.uniforms.p2.x < 0.5 { box = merged(Array(call.reads.prefix(1))) }
                case "fragment_FilmGrain":
                    if call.uniforms.p2.x == 0, call.uniforms.p2.z == 0 { box = merged(Array(call.reads.prefix(1))) }
                case "fragment_DropShadowH", "fragment_DropShadow":
                    let step = max(max(call.uniforms.p0.z, 0) * pixelScale * 0.875, 0.35)
                    let offset = abs(call.uniforms.p0.x) * 0.2 * Float(longEdge)
                    let reach = Int((offset + 12 * step + 3).rounded(.up))
                    box = merged(call.reads)?.expanded(reach, width: width, height: height)
                default:
                    break
                }
            case .blend(let call):
                box = merged(call.sources)
            case .inkField(let call):
                // A blur only (no offset, no shake): its result is empty beyond 3 sigma from the source's box.
                if call.weight == 0, call.roughness <= 0, call.grainEdge <= 0, call.softness <= 0, call.spread > 0 {
                    box = merged([call.sourceKey])?.expanded(Int((call.spread * pixelScale * 3).rounded(.up)) + 2, width: width, height: height)
                }
            default:
                break
            }
            if let found = box, !found.covers(width: width, height: height) {
                result[index] = found
                if let key = step.target { boxOfKey[key] = found }
            }
        }
        return result
    }

    /// The scissor box of each step (its region box, else its demand box) and its demand box alone, for the dirty check.
    private func frameBoxes(_ steps: [IRStep], target: MTLTexture) -> (boxes: [PixelBox?], demand: [PixelBox?]) {
        let none = [PixelBox?](repeating: nil, count: steps.count)
        guard regionsEnabled else { lastFrameDemandBoxes = 0; return (none, none) }
        var boxes = regionBoxes(steps, width: target.width, height: target.height)
        let demand = demandBoxes(steps, width: target.width, height: target.height)
        for index in steps.indices where boxes[index] == nil { boxes[index] = demand[index] }
        lastFrameDemandBoxes = demand.compactMap { $0 }.count
        return (boxes, demand)
    }

    /// For each step, the box of its target that the later steps read, or nil when they can read all of it (I-REN-14).
    /// Only a draw whose every reader is a `fragment_NodeTransform` gets one: the transform is affine, so the corners of
    /// the frame give the box it samples, widened by 2 pixels for the bilinear taps. The pass clears its target and draws
    /// only inside the box; the pixels it skips are never read. A transform that wraps (mirror or repeat edges) past the
    /// texture can read anywhere, so it gives no box.
    private func demandBoxes(_ steps: [IRStep], width: Int, height: Int) -> [PixelBox?] {
        var readers: [String: [DrawCall]] = [:]
        var otherReads: Set<String> = []
        for step in steps {
            if case .draw(let call) = step, call.entry == "fragment_NodeTransform", call.reads.count == 1 {
                readers[call.reads[0], default: []].append(call)
            } else {
                otherReads.formUnion(step.reads)
            }
        }
        var result = [PixelBox?](repeating: nil, count: steps.count)
        let aspect = height > 0 ? Float(width) / Float(height) : 1
        for (index, step) in steps.enumerated() {
            guard case .draw(let call) = step, call.cacheKey == nil, let key = call.targetKey,
                  !otherReads.contains(key), !pool.mipKeys.contains(key), let calls = readers[key] else { continue }
            var box: PixelBox?
            for reader in calls {
                guard let read = Self.transformReadBox(reader.uniforms, aspect: aspect, width: width, height: height) else { box = nil; break }
                box = box.map { $0.union(read) } ?? read
            }
            if let box, !box.covers(width: width, height: height) { result[index] = box }
        }
        return result
    }

    /// The pixels of its input that `fragment_NodeTransform` samples with these uniforms (p0 = scale, rotation in degrees,
    /// offset; p1 = anchor, edges), or nil when it can sample outside the texture's unit square under mirror or repeat edges.
    static func transformReadBox(_ u: NodeUniforms, aspect: Float, width: Int, height: Int) -> PixelBox? {
        let scale = u.p0.x
        guard scale != 0, scale.isFinite else { return nil }
        let rad = u.p0.y * 0.017453292519943295
        let cs = cos(rad), sn = sin(rad)
        let anchor = SIMD2(u.p1.x, u.p1.y)
        var lo = SIMD2<Float>(repeating: .infinity), hi = SIMD2<Float>(repeating: -.infinity)
        for corner in [SIMD2<Float>(0, 0), SIMD2(1, 0), SIMD2(0, 1), SIMD2(1, 1)] {
            let cx = (corner.x - anchor.x) / scale, cy = (corner.y - anchor.y) / scale
            let sqx = cx * aspect
            let t = SIMD2(((sqx * cs - cy * sn) / aspect) - u.p0.z + anchor.x, (sqx * sn + cy * cs) - u.p0.w + anchor.y)
            lo = simd_min(lo, t)
            hi = simd_max(hi, t)
        }
        let edges = Int(u.p1.z + 0.5)
        let inside = lo.x >= 0 && lo.y >= 0 && hi.x <= 1 && hi.y <= 1
        // 0: the sampler clamps; 1: outside reads nothing. Both read only inside the unit square.
        if !inside, edges != 0, edges != 1 { return nil }
        lo = simd_clamp(lo, SIMD2(repeating: 0), SIMD2(repeating: 1))
        hi = simd_clamp(hi, SIMD2(repeating: 0), SIMD2(repeating: 1))
        guard lo.x.isFinite, hi.x.isFinite, lo.y.isFinite, hi.y.isFinite else { return nil }
        let margin = 2
        return PixelBox(
            x0: max(Int((lo.x * Float(width)).rounded(.down)) - margin, 0),
            y0: max(Int((lo.y * Float(height)).rounded(.down)) - margin, 0),
            x1: min(Int((hi.x * Float(width)).rounded(.up)) + margin, width),
            y1: min(Int((hi.y * Float(height)).rounded(.up)) + margin, height))
    }

    /// A simulation keeps state between frames, so its step runs every frame.
    private func isStateful(_ step: IRStep) -> Bool {
        guard case .draw(let call) = step else { return false }
        return SimulationHistory.catalog[call.component] != nil
    }

    private static let mipInputEntries: Set<String> = ["fragment_LensDistortion", "fragment_DropShadowH", "fragment_DropShadow", "fragment_Defocus", "fragment_Smudge", "fragment_Distress", "fragment_FocusPeak", "fragment_Bleed", "fragment_Blur", "fragment_SmudgeStroke", "fragment_CRT"]

    /// Keys that only mip consumers read: their render target carries the chain itself, so `mippedCopy` needs no
    /// copy. A key that any other step reads keeps a plain texture, so no other pass samples a chain.
    private func mipSourceKeys(_ steps: [IRStep]) -> Set<String> {
        var mipReads: [String: Int] = [:]
        var allReads: [String: Int] = [:]
        for step in steps {
            for key in step.reads { allReads[key, default: 0] += 1 }
            switch step {
            case .draw(let call):
                if Self.mipInputEntries.contains(call.entry), let key = call.reads.first { mipReads[key, default: 0] += 1 }
                if call.entry == "fragment_Halation", call.reads.count > 1, call.extended.first.map({ $0.x > 0 }) == true {
                    mipReads[call.reads[1], default: 0] += 1
                }
            case .bloom(let call):
                if call.mode == .truncatedGaussian, pixelScale >= 1.5 { mipReads[call.sourceKey, default: 0] += 1 }
            default:
                break
            }
        }
        return Set(mipReads.filter { $0.value == allReads[$0.key] }.keys)
    }

    /// A key that gains or loses its chain gets another texture, so a reused (skipped) producer would leave the
    /// reader a stale one: run every step this frame.
    private func applyMipKeys(_ steps: [IRStep]) {
        let keys = mipSourceKeys(steps)
        if keys != pool.mipKeys { invalidateStepCache() }
        pool.mipKeys = keys
    }

    /// Throws the GPU error that an earlier `encode` frame reported when its buffer completed, once.
    private func throwPendingGPUError() throws {
        let pending = completion.error.withLock { value -> (any Error)? in
            defer { value = nil }
            return value
        }
        if let pending { throw LumenEngineError.commandBuffer(pending.localizedDescription) }
    }

    /// A frame into the drawable (queued, not waited for) or into a texture (committed and waited for).
    func render(
        ir: CompositionIR,
        time: Float,
        target: MTLTexture,
        present: MTLDrawable? = nil
    ) throws -> [String] {
        try throwPendingGPUError()
        guard let commandBuffer = context.commandQueue.makeCommandBuffer() else {
            throw LumenEngineError.commandBuffer("The queue did not make a command buffer.")
        }
        let (mediaMs, encodeStart) = try encodeFrame(ir: ir, time: time, target: target, commandBuffer: commandBuffer, present: present)
        if let present {
            // Live frames are pipelined: the CPU does not wait for the GPU. Up to `maxFramesInFlight`
            // frames are queued, so the next frame's timeline, composition and encoding overlap this
            // frame's GPU work. The queue keeps resource order (tracked hazards).
            commandBuffer.present(present)
            framesInFlight.wait()
            commandBuffer.addCompletedHandler { [framesInFlight] _ in framesInFlight.signal() }
            commandBuffer.commit()
            return mediaWarnings
        }
        let encodeMs = Date().timeIntervalSince(encodeStart) * 1000
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error {
            throw LumenEngineError.commandBuffer(error.localizedDescription)
        }
        completion.stats.withLock { $0 = (mediaMs, encodeMs, (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000) }
        return mediaWarnings
    }

    /// A frame into `target`, encoded into the caller's buffer. The caller commits it and decides whether to wait.
    /// - Ensures: media is resolved before encoding; the GPU time and a GPU error of the buffer are recorded when it
    ///   completes (`lastFrameMs`, and the next `render` or `encode` call throws the error).
    func encode(ir: CompositionIR, time: Float, target: MTLTexture, commandBuffer: MTLCommandBuffer) throws -> [String] {
        try throwPendingGPUError()
        let (mediaMs, encodeStart) = try encodeFrame(ir: ir, time: time, target: target, commandBuffer: commandBuffer, present: nil,
                                                     drainsEngineQueue: commandBuffer.commandQueue !== context.commandQueue)
        let encodeMs = Date().timeIntervalSince(encodeStart) * 1000
        let completion = completion
        completion.stats.withLock { $0 = (mediaMs, encodeMs, $0.gpu) }
        commandBuffer.addCompletedHandler { finished in
            if let error = finished.error {
                completion.error.withLock { if $0 == nil { $0 = error } }
            } else {
                completion.stats.withLock { $0.gpu = (finished.gpuEndTime - finished.gpuStartTime) * 1000 }
            }
        }
        return mediaWarnings
    }

    /// Media, plan and every step of the frame, encoded into `commandBuffer`. Does not commit.
    /// - `drainsEngineQueue`: the buffer is on a queue other than the engine queue. Photo uploads are committed on the
    ///   engine queue without a wait (`MediaUploads.uploadMipped`) because that queue orders them before the frame, so
    ///   here the engine queue is drained once the media is prepared.
    private func encodeFrame(
        ir: CompositionIR,
        time: Float,
        target: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        present: MTLDrawable?,
        drainsEngineQueue: Bool = false
    ) throws -> (mediaMs: Double, encodeStart: Date) {
        guard target.width > 0, target.height > 0 else {
            throw LumenEngineError.invalidSize(target.width, target.height)
        }
        mediaWarnings = []
        canvasLongEdge = max(target.width, target.height)
        pixelScale = designHeight > 0 ? Float(target.height) / designHeight : 1
        pool.beginFrame(width: target.width, height: target.height)
        applyMipKeys(ir.steps)
        let mediaStart = Date()
        try prepareMedia(ir.media, width: target.width, height: target.height)
        let mediaMs = Date().timeIntervalSince(mediaStart) * 1000
        if PassExecutor.profileMode != nil {
            FileHandle.standardError.write(Data(String(format: "%7.1f ms  prepareMedia (CPU)\n", Date().timeIntervalSince(mediaStart) * 1000).utf8))
        }
        if drainsEngineQueue, let drain = context.commandQueue.makeCommandBuffer() {
            drain.commit()
            drain.waitUntilCompleted()
        }
        let plan = planFrame(ir.steps, target: target)
        if PassExecutor.profileMode != nil, present == nil {
            try profile(ir: ir, run: plan.run, time: time, target: target)
        }
        if commandBuffer.label == nil { commandBuffer.label = "LumenEngine.frame" }
        let encodeStart = Date()
        try encodeSteps(ir: ir, plan: plan, time: time, target: target, commandBuffer: commandBuffer, encodeStart: encodeStart)
        return (mediaMs, encodeStart)
    }

    /// The steps of `plan` that run, in order, with each render target released after its last use.
    private func encodeSteps(ir: CompositionIR, plan: (run: [Bool], retain: Set<String>, boxes: [PixelBox?]), time: Float, target: MTLTexture,
                             commandBuffer: MTLCommandBuffer, encodeStart: Date) throws {
        lastFrameExecutedSteps = plan.run.filter { $0 }.count
        lastFrameSkippedSteps = ir.steps.count - lastFrameExecutedSteps
        // Each render target lives from its first step to its last: release it then, so the next target
        // reuses the texture. Keys of cached draws (paper field) and of reused results stay bound.
        var lastUse: [String: Int] = [:]
        var pinned: Set<String> = plan.retain
        for (index, step) in ir.steps.enumerated() {
            if case .draw(let call) = step, call.cacheKey != nil, let key = call.targetKey { pinned.insert(key) }
            guard plan.run[index] else { continue }
            for key in step.reads { lastUse[key] = index }
            if let key = step.target { lastUse[key] = index }
        }
        var releaseAfter: [Int: [String]] = [:]
        for (key, index) in lastUse where key.hasPrefix("rtt:") { releaseAfter[index, default: []].append(key) }
        pool.pinned = pinned
        pool.releaseUnused(keeping: Set(lastUse.keys))
        pool.resetStats()
        for (index, step) in ir.steps.enumerated() where plan.run[index] {
            try encode(step, time: time, destination: target, commandBuffer: commandBuffer, box: plan.boxes[index])
            for key in releaseAfter[index] ?? [] { pool.release(key: key) }
        }
        if PassExecutor.profileMode != nil {
            FileHandle.standardError.write(Data(String(format: "%7.2f ms  encode (CPU, %d steps)\n", Date().timeIntervalSince(encodeStart) * 1000, ir.steps.count).utf8))
        }
    }

    /// Development aid (`SHADER_PROFILE=1`): runs the frame once to warm up, then once with one
    /// command buffer per step and prints each step's GPU time to stderr.
    private func profile(ir: CompositionIR, run: [Bool], time: Float, target: MTLTexture) throws {
        for pass in 0..<2 {
            var rows: [(String, Double)] = []
            for (index, step) in ir.steps.enumerated() where run[index] {
                guard let commandBuffer = context.commandQueue.makeCommandBuffer() else { break }
                try encode(step, time: time, destination: target, commandBuffer: commandBuffer)
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()
                let name: String
                switch step {
                case .draw(let call): name = "draw \(call.entry) \(call.nodeID)"
                case .blend(let call): name = "blend \(call.label)"
                case .bloom(let call): name = "bloom \(call.label)"
                case .bloomChain(let call): name = "bloomChain \(call.label)"
                case .inkField(let call): name = "inkField \(call.label)"
                case .haloField(let call): name = "haloField \(call.label)"
                }
                rows.append((name, (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000))
            }
            if pass == 1 {
                let total = rows.reduce(0) { $0 + $1.1 }
                let limit = PassExecutor.profileMode == "all" ? rows.count : 14
                for row in rows.sorted(by: { $0.1 > $1.1 }).prefix(limit) {
                    FileHandle.standardError.write(Data(String(format: "%7.2f ms  %@\n", row.1, row.0).utf8))
                }
                FileHandle.standardError.write(Data(String(format: "%7.2f ms  TOTAL (%d steps)\n", total, rows.count).utf8))
            }
        }
    }

    func readLinearPixels(from texture: MTLTexture) throws -> FrameReadback {
        guard texture.pixelFormat == .rgba16Float else {
            throw LumenEngineError.readback("Readback expects rgba16Float. The texture is \(texture.pixelFormat.rawValue).")
        }
        let shared = try pool.makeReadbackTexture(matching: texture)
        guard let commandBuffer = context.commandQueue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw LumenEngineError.readback("Blit encoder was not created.")
        }
        blit.copy(
            from: texture,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
            to: shared,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error {
            throw LumenEngineError.readback(error.localizedDescription)
        }
        let width = shared.width
        let height = shared.height
        let rowBytes = width * 8
        var bytes = [UInt8](repeating: 0, count: rowBytes * height)
        bytes.withUnsafeMutableBytes { raw in
            shared.getBytes(
                raw.baseAddress!,
                bytesPerRow: rowBytes,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }
        var pixels: [SIMD4<Float>] = []
        pixels.reserveCapacity(width * height)
        for index in 0..<(width * height) {
            let base = index * 8
            let r = float16(bytes, base)
            let g = float16(bytes, base + 2)
            let b = float16(bytes, base + 4)
            let a = float16(bytes, base + 6)
            pixels.append(SIMD4(r, g, b, a))
        }
        return FrameReadback(width: width, height: height, pixels: pixels)
    }

    private func encode(_ step: IRStep, time: Float, destination: MTLTexture, commandBuffer: MTLCommandBuffer, box: PixelBox? = nil) throws {
        if let target = step.target, step.reads.contains(target) {
            throw LumenEngineError.hazard("A pass reads its own output \(target).")
        }
        switch step {
        case .draw(let call):
            try encodeDraw(call, time: time, destination: destination, commandBuffer: commandBuffer, box: box)
        case .blend(let call):
            let texture = try resolveTarget(call.targetKey, destination: destination, shaderWrite: false)
            guard let encoder = renderEncoder(target: texture, commandBuffer: commandBuffer, clear: true) else {
                throw LumenEngineError.commandBuffer("Blend pass encoder was not created.")
            }
            defer { encoder.endEncoding() }
            limit(encoder, to: box, target: texture)
            let pipeline = try pipelines.pipeline(entry: "fragment_Blit", format: texture.pixelFormat, blend: true)
            let viewport = SIMD2<Float>(Float(texture.width), Float(texture.height))
            for source in call.sources {
                encoder.setRenderPipelineState(pipeline)
                let resources = FragmentResources(
                    uniforms: NodeUniforms().pack(time: time, viewport: viewport, pixelScale: pixelScale),
                    textures: try readSlots([source])
                )
                bindFragmentResources(resources, encoder: encoder)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
        case .bloom(let call):
            try encodeBloom(call, commandBuffer: commandBuffer)
        case .bloomChain(let call):
            try encodeBloomChain(call, commandBuffer: commandBuffer)
        case .inkField(let call):
            try encodeInkField(call, time: time, commandBuffer: commandBuffer, box: box)
        case .haloField(let call):
            try encodeHaloField(call, commandBuffer: commandBuffer)
        }
    }

    /// First fragment buffer slot of a vector Glass outline (after `BindSlot.uniforms` 0 and `.extendedUniforms` 1).
    static let outlineBufferBase = 2

    /// The one bind path for every fullscreen draw (see `BindSlot`).
    func bindFragmentResources(_ resources: FragmentResources, encoder: MTLRenderCommandEncoder) {
        resources.uniforms.withUnsafeBytes { raw in
            encoder.setFragmentBytes(raw.baseAddress!, length: raw.count, index: BindSlot.uniforms.index)
        }
        if !resources.extended.isEmpty {
            var block = resources.extended
            encoder.setFragmentBytes(
                &block,
                length: block.count * MemoryLayout<SIMD4<Float>>.stride,
                index: BindSlot.extendedUniforms.index
            )
        }
        for entry in resources.textures {
            encoder.setFragmentTexture(entry.texture, index: entry.slot.index)
        }
        if let shape = resources.vector {
            var info = shape.info
            encoder.setFragmentBytes(&info, length: MemoryLayout<OutlineInfo>.stride, index: Self.outlineBufferBase)
            encoder.setFragmentBuffer(shape.cells, offset: 0, index: Self.outlineBufferBase + 1)
            encoder.setFragmentBuffer(shape.cellSegments, offset: 0, index: Self.outlineBufferBase + 2)
        }
        encoder.setFragmentSamplerState(context.linearClamp, index: BindSlot.linearClamp.index)
    }

    /// Group 1 / group 3 slots for the keys a pass reads, in read order.
    private func readSlots(_ keys: [String]) throws -> [(slot: BindSlot, texture: MTLTexture)] {
        var slots: [(slot: BindSlot, texture: MTLTexture)] = []
        for (index, key) in keys.enumerated() {
            if let media = pool.mediaTexture(key: key) {
                slots.append((.media(index), media))
            } else {
                slots.append((.texture(index), try textureForRead(key, shaderWrite: false)))
            }
        }
        return slots
    }

    /// Draw only inside `box` (the rest of the target was cleared by the pass).
    private func limit(_ encoder: MTLRenderCommandEncoder, to box: PixelBox?, target: MTLTexture) {
        guard let box else { return }
        let x0 = min(max(box.x0, 0), target.width - 1), y0 = min(max(box.y0, 0), target.height - 1)
        let x1 = min(max(box.x1, x0 + 1), target.width), y1 = min(max(box.y1, y0 + 1), target.height)
        encoder.setScissorRect(MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
    }

    /// The outline buffers of a vector Glass draw: what `prepareVector` stored for this frame (the shape, or the placeholder).
    /// nil for a draw without an outline.
    private func outlineBuffers(for call: DrawCall) throws -> VectorShapeBuffers? {
        guard let key = call.vectorKey else { return nil }
        return try vectorShapes[key] ?? context.vectorShapes.placeholder(device: context.device)
    }

    private func encodeDraw(_ call: DrawCall, time: Float, destination: MTLTexture, commandBuffer: MTLCommandBuffer, box: PixelBox? = nil) throws {
        let target = try resolveTarget(call.targetKey, destination: destination, shaderWrite: false)
        if let cacheKey = call.cacheKey, let targetKey = call.targetKey {
            // Input-free result: keep it until the key or the canvas size changes.
            let identity = "\(cacheKey)|\(target.width)x\(target.height)|\(ObjectIdentifier(target).hashValue)"
            if cachedFields[targetKey] == identity { return }
            cachedFields[targetKey] = identity
        }
        var textures = try readSlots(call.reads)
        var block = call.uniforms
        // These passes read their first input at a mip level that matches their tap spacing.
        if Self.mipInputEntries.contains(call.entry), !textures.isEmpty {
            let mip = try pool.mippedCopy(of: textures[0].texture, key: "mip:\(call.nodeID):\(call.entry)", commandBuffer: commandBuffer)
            textures[0] = (textures[0].slot, mip)
        }
        // Halation streaks read the soft core (input 1) at mip levels matched to their tap spacing.
        if call.entry == "fragment_Halation", textures.count > 1, call.extended.first.map({ $0.x > 0 }) == true {
            let mip = try pool.mippedCopy(of: textures[1].texture, key: "mip:\(call.nodeID):halo-core", commandBuffer: commandBuffer)
            textures[1] = (textures[1].slot, mip)
        }
        if call.entry == "fragment_Image", let key = call.reads.first, let image = pool.mediaTexture(key: key) {
            block.p0.y = Float(image.width)
            block.p0.z = Float(image.height)
        }
        if call.entry == "fragment_FilmGrain", block.p0.z > 0 {
            block.p0.w = time * 10
        }
        let viewport = SIMD2(Float(target.width), Float(target.height))

        // Simulation history: read at the first free texture slot, display at the next one.
        // `write` is a kernel target only.
        var historyKey: String?
        if let spec = SimulationHistory.catalog[call.component] {
            let key = "sim:\(call.nodeID):\(call.component)"
            let binding = try simulations.binding(key: key, spec: spec, device: context.device)
            try clearPendingHistory(commandBuffer: commandBuffer)
            if let kernel = try historyKernel(for: call.component) {
                try dispatchHistoryKernel(
                    kernel,
                    binding: binding,
                    spec: spec,
                    reads: textures.map(\.texture),
                    uniforms: block.pack(time: time, viewport: viewport, pixelScale: pixelScale),
                    commandBuffer: commandBuffer
                )
                historyKey = key
            }
            textures.append((.texture(textures.count), binding.read))
            textures.append((.texture(textures.count), binding.display))
        }

        guard let encoder = renderEncoder(target: target, commandBuffer: commandBuffer, clear: true) else {
            throw LumenEngineError.commandBuffer("Draw encoder was not created.")
        }
        let pipeline = try pipelines.pipeline(entry: call.entry, format: target.pixelFormat, blend: false, vectorShape: call.vectorKey != nil,
                                              variant: FragmentVariant.constant(for: call, enabled: variantsEnabled))
        encoder.setRenderPipelineState(pipeline)
        limit(encoder, to: box, target: target)
        let vector = try outlineBuffers(for: call)
        let resources = FragmentResources(
            uniforms: block.pack(time: time, viewport: viewport, pixelScale: pixelScale),
            extended: call.extended,
            textures: textures,
            vector: vector
        )
        bindFragmentResources(resources, encoder: encoder)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        // Swap only when a real kernel advanced the state. A single-pass draw is not the sim.
        if let historyKey {
            simulations.swap(key: historyKey)
        }
    }

    // MARK: Simulation history

    private func historyKernel(for component: String) throws -> MTLComputePipelineState? {
        let name = "kernelHistory_\(component)"
        if let cached = historyKernels[name] {
            return cached
        }
        if missingHistoryKernels.contains(name) {
            return nil
        }
        guard context.library.makeFunction(name: name) != nil else {
            missingHistoryKernels.insert(name)
            return nil
        }
        let pipeline = try pipelines.compute(name: name)
        historyKernels[name] = pipeline
        return pipeline
    }

    /// Kernel contract (ParityReports/SHARED_KIT.md): texture(0) read, texture(1) write,
    /// texture(2) display, texture(3...) the pass reads, then extra slots by name (read, write).
    /// buffer(0) is ShaderUniforms. The grid is the sim size.
    private func dispatchHistoryKernel(
        _ pipeline: MTLComputePipelineState,
        binding: HistoryBinding,
        spec: SimulationSpec,
        reads: [MTLTexture],
        uniforms: Data,
        commandBuffer: MTLCommandBuffer
    ) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw LumenEngineError.commandBuffer("History kernel encoder was not created.")
        }
        defer { encoder.endEncoding() }
        encoder.setComputePipelineState(pipeline)
        var textures: [MTLTexture] = [binding.read, binding.write, binding.display]
        textures.append(contentsOf: reads)
        for name in spec.extraSlots.sorted() {
            if let read = binding.extraRead[name], let write = binding.extraWrite[name] {
                textures.append(read)
                textures.append(write)
            }
        }
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(texture, index: index)
        }
        uniforms.withUnsafeBytes { raw in
            encoder.setBytes(raw.baseAddress!, length: raw.count, index: 0)
        }
        dispatchGrid(encoder, width: spec.width, height: spec.height)
    }

    private func clearPendingHistory(commandBuffer: MTLCommandBuffer) throws {
        let pending = simulations.pendingClears
        guard !pending.isEmpty else { return }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw LumenEngineError.commandBuffer("History clear encoder was not created.")
        }
        defer { encoder.endEncoding() }
        encoder.setComputePipelineState(try pipelines.compute(name: "kernelClearTexture"))
        for texture in pending {
            encoder.setTexture(texture, index: 0)
            dispatchGrid(encoder, width: texture.width, height: texture.height)
        }
        simulations.markCleared()
    }

    // MARK: Blur kit (gpu/kit/blur.ts)

    private func encodeBloom(_ call: BloomCall, commandBuffer: MTLCommandBuffer) throws {
        let source = try textureForRead(call.sourceKey, shaderWrite: false)
        let inputWidth = pool.width
        let inputHeight = pool.height
        switch call.mode {
        case .variableShape:
            // withBloomCompute: extract at aspect-aware res, then the variable blur with input
            // dims = compute dims (scaleY 1) and uniform radius = the size prop in pixels.
            let res = BlurKit.aspectAwareComputeRes(width: inputWidth, height: inputHeight)
            let bright = try pool.computeTarget(key: call.targetKey + ":bright", width: res.width, height: res.height)
            let intermediate = try pool.computeTarget(key: call.targetKey + ":h", width: res.width, height: res.height)
            let output = try pool.computeTarget(key: call.targetKey, width: res.width, height: res.height)
            var extract = BlurKitParams()
            extract.inputWidth = Float(inputWidth)
            extract.inputHeight = Float(inputHeight)
            extract.computeWidth = Float(res.width)
            extract.computeHeight = Float(res.height)
            extract.threshold = call.threshold
            try withComputeEncoder(commandBuffer, "Bloom") { encoder in
                try dispatchKit("kernelBloomExtractSoftKnee", textures: [source, bright], weights: nil, params: extract, encoder: encoder)
                var blur = BlurKitParams()
                blur.inputWidth = Float(res.width)
                blur.inputHeight = Float(res.height)
                blur.computeWidth = Float(res.width)
                blur.computeHeight = Float(res.height)
                blur.radius = call.radius
                blur.jitter = BlurKit.bloomJitter
                blur.scaleY = 1
                let weights = BlurKit.fixedWeights()
                try dispatchKit("kernelVariableBlurH", textures: [bright, intermediate], weights: weights, params: blur, encoder: encoder)
                try dispatchKit("kernelVariableBlurV", textures: [intermediate, output], weights: weights, params: blur, encoder: encoder)
            }
        case .truncatedGaussian:
            // createGaussianBlurCompute defaults: fixed 1024x640, H taps in input pixels,
            // V taps in compute pixels with sigma / scaleY.
            let width = BlurKit.defaultComputeWidth
            let height = BlurKit.defaultComputeHeight
            let intermediate = try pool.computeTarget(key: call.targetKey + ":h", width: width, height: height)
            let output = try pool.computeTarget(key: call.targetKey, width: width, height: height)
            // Sigma is in input pixels. The plan keeps 24 taps and spreads them with a stride when 3 sigma is wider (v5), so
            // a larger render reads a mip level of the source (a box prefilter) and scales the radius to that level. At pixelScale < 2 it reads
            // level 0 with the radius scaled; at 1 nothing changes.
            var kitSource = source
            var levelScale = 1.0
            if pixelScale >= 1.5 {
                // Round the level up, so the radius scale (ps / 2^level) stays at or below 1, so the sigma
                // (and the stride) at the mip level are never larger than at the canvas size.
                let level = min(Int(log2(Double(pixelScale)).rounded(.up)), 4)
                let mip = try pool.mippedCopy(of: source, key: call.targetKey + ":mip", commandBuffer: commandBuffer)
                kitSource = try pool.mipLevelView(of: mip, level: level)
                levelScale = Double(1 << level)
            }
            let kitWidth = kitSource.width
            let kitHeight = kitSource.height
            let radius = Double(call.radius) * Double(pixelScale) / levelScale
            let sigmas = BlurKit.truncatedSigmas(radius: radius, inputHeight: kitHeight, computeHeight: height)
            let h = BlurKit.fixedPassPlan(sigma: sigmas.h)
            let v = BlurKit.fixedPassPlan(sigma: sigmas.v)
            var params = BlurKitParams()
            params.inputWidth = Float(kitWidth)
            params.inputHeight = Float(kitHeight)
            params.computeWidth = Float(width)
            params.computeHeight = Float(height)
            params.activeHalf = Int32(h.activeHalf)
            params.stride = Float(h.stride)
            try withComputeEncoder(commandBuffer, "Blur kit") { encoder in
                try dispatchKit("kernelGaussianFixedH", textures: [kitSource, intermediate], weights: h.weights, params: params, encoder: encoder)
                params.activeHalf = Int32(v.activeHalf)
                params.stride = Float(v.stride)
                try dispatchKit("kernelGaussianFixedV", textures: [intermediate, output], weights: v.weights, params: params, encoder: encoder)
            }
        }
    }

    // MARK: Bloom chain (native Bloom)

    /// Mip-chain bloom. Level 0 is half the design (canvas) size, so the spread is the same at every
    /// pixelScale; a larger render first steps down at render res until it is at most 2.5x level 0.
    /// Levels halve until the short edge is under 16 texels (at most 9 levels). The result lands in
    /// `targetKey` at level-0 size; the composite upsamples it with a tent.
    private func encodeBloomChain(_ call: BloomChainCall, commandBuffer: MTLCommandBuffer) throws {
        let source = try textureForRead(call.sourceKey, shaderWrite: false)
        let scale = max(pixelScale, 1e-3)
        var levelWidth = max(1, Int((Float(pool.width) / scale / 2).rounded()))
        var levelHeight = max(1, Int((Float(pool.height) / scale / 2).rounded()))
        var sizes: [(Int, Int)] = []
        while sizes.count < 9 {
            sizes.append((levelWidth, levelHeight))
            if min(levelWidth, levelHeight) < 16 { break }
            levelWidth = (levelWidth + 1) / 2
            levelHeight = (levelHeight + 1) / 2
        }
        var params = BloomChainParams(
            threshold: call.threshold,
            knee: call.knee,
            scatter: call.scatter,
            karis: call.karis ? 1 : 0
        )

        try withComputeEncoder(commandBuffer, "Bloom chain") { encoder in
            var input = source
            var step = 0
            while Float(input.width) > Float(sizes[0].0) * 2.5 {
                let pre = try pool.computeTarget(
                    key: call.targetKey + ":pre\(step)",
                    width: max(1, (input.width + 1) / 2),
                    height: max(1, (input.height + 1) / 2)
                )
                try dispatchBloom("kernelBloomDownsample", textures: [input, pre], params: &params, encoder: encoder)
                input = pre
                step += 1
            }

            var down: [MTLTexture] = []
            for (index, size) in sizes.enumerated() {
                let level = try pool.computeTarget(key: call.targetKey + ":d\(index)", width: size.0, height: size.1)
                let kernel = index == 0 ? "kernelBloomPrefilter" : "kernelBloomDownsample"
                try dispatchBloom(kernel, textures: [index == 0 ? input : down[index - 1], level], params: &params, encoder: encoder)
                down.append(level)
            }

            // Up: u[last] = d[last]; u[i] = mix(d[i], tent(u[i + 1]), scatter). u[0] is the target key.
            var coarse = down[down.count - 1]
            for index in stride(from: down.count - 2, through: 0, by: -1) {
                let key = index == 0 ? call.targetKey : call.targetKey + ":u\(index)"
                let up = try pool.computeTarget(key: key, width: sizes[index].0, height: sizes[index].1)
                try dispatchBloom("kernelBloomUpsample", textures: [coarse, down[index], up], params: &params, encoder: encoder)
                coarse = up
            }
            if down.count == 1 {
                let only = try pool.computeTarget(key: call.targetKey, width: sizes[0].0, height: sizes[0].1)
                try dispatchBloom("kernelBloomDownsample", textures: [down[0], only], params: &params, encoder: encoder)
            }
        }
    }

    /// TextTexture ink field. Offset: seed the 0.5-alpha edge, jump-flood from the smallest power of two
    /// that covers |weight| + roughness + softness (+1 pass), then cut the coverage at the offset distance. Spread:
    /// H then V Gaussian. All at render res; sizes in design pixels × pixelScale.
    private func encodeInkField(_ call: InkFieldCall, time: Float, commandBuffer: MTLCommandBuffer, box: PixelBox? = nil) throws {
        let source = try textureForRead(call.sourceKey, shaderWrite: false)
        let width = pool.width
        let height = pool.height
        var field = source
        try withComputeEncoder(commandBuffer, "Ink field") { encoder in
            if call.weight != 0 || call.roughness > 0 || call.grainEdge > 0 || call.softness > 0 {
                let seedA = try pool.computeTarget(key: call.targetKey + ":jfa0", width: width, height: height, format: .rg32Float)
                let seedB = try pool.computeTarget(key: call.targetKey + ":jfa1", width: width, height: height, format: .rg32Float)
                try dispatchInk("kernelInkSeed", textures: [source, seedA], bytes: nil, encoder: encoder)
                let reach = (abs(call.weight) + call.roughness + call.grainEdge + call.softness) * pixelScale + 2
                var step = 1
                while Float(step) < reach, step < max(width, height) { step *= 2 }
                var steps: [Int] = []
                while step >= 1 { steps.append(step); step /= 2 }
                steps.append(1)
                var read = seedA
                var write = seedB
                for jump in steps {
                    var value = Int32(jump)
                    try dispatchInk("kernelInkJumpFlood", textures: [read, write], bytes: Data(bytes: &value, count: 4), encoder: encoder)
                    swap(&read, &write)
                }
                let offset = try pool.computeTarget(key: call.targetKey + (call.spread > 0 ? ":offset" : ""), width: width, height: height)
                let frame = call.animated ? (time * max(call.fps, 0)).rounded(.down) : 0
                var params = InkOffsetParams(
                    weight: call.weight * pixelScale,
                    roughness: call.roughness * pixelScale,
                    roughnessScale: call.roughnessScale,
                    pixelScale: pixelScale,
                    seed: call.seed + frame,
                    softness: call.softness * pixelScale,
                    grainEdge: call.grainEdge * pixelScale,
                    grainSize: call.grainSize
                )
                try dispatchInk("kernelInkOffset", textures: [source, read, offset], bytes: Data(bytes: &params, count: MemoryLayout<InkOffsetParams>.stride), encoder: encoder)
                field = offset
            }
            if call.spread > 0 {
                let horizontal = try pool.computeTarget(key: call.targetKey + ":h", width: width, height: height)
                let output = try pool.computeTarget(key: call.targetKey, width: width, height: height)
                var params = InkBlurParams(sigma: call.spread * pixelScale, horizontal: 1)
                // `box` is the plan's result box (the source's box widened by the taps' reach): the passes write zeros outside it.
                if let box, call.weight == 0, call.roughness <= 0, call.grainEdge <= 0, call.softness <= 0 {
                    params.box = SIMD4(Float(box.x0), Float(box.y0), Float(box.x1), Float(box.y1))
                }
                try dispatchInk("kernelInkBlur", textures: [field, horizontal], bytes: Data(bytes: &params, count: MemoryLayout<InkBlurParams>.stride), encoder: encoder)
                params.horizontal = 0
                try dispatchInk("kernelInkBlur", textures: [horizontal, output], bytes: Data(bytes: &params, count: MemoryLayout<InkBlurParams>.stride), encoder: encoder)
            }
        }
    }

    /// Halation fields. Core: H then V Gaussian of the child layer, sigma = softness.
    /// Glow: seeds on the core's 0.5-alpha edge, jump flood from the power of two that covers the falloff
    /// (6 e-folds, 3.5 sigmas or the linear end, plus spread), then `kernelHaloGlow` writes the falloff.
    private func encodeHaloField(_ call: HaloFieldCall, commandBuffer: MTLCommandBuffer) throws {
        let source = try textureForRead(call.sourceKey, shaderWrite: false)
        let width = pool.width
        let height = pool.height
        let horizontal = try pool.computeTarget(key: call.coreKey + ":h", width: width, height: height)
        let core = try pool.computeTarget(key: call.coreKey, width: width, height: height)
        try withComputeEncoder(commandBuffer, "Halo field") { encoder in
            var blur = InkBlurParams(sigma: max(call.softness, 0.01) * pixelScale, horizontal: 1)
            try dispatchInk("kernelInkBlur", textures: [source, horizontal], bytes: Data(bytes: &blur, count: MemoryLayout<InkBlurParams>.stride), encoder: encoder)
            blur.horizontal = 0
            try dispatchInk("kernelInkBlur", textures: [horizontal, core], bytes: Data(bytes: &blur, count: MemoryLayout<InkBlurParams>.stride), encoder: encoder)

            let seedA = try pool.computeTarget(key: call.glowKey + ":jfa0", width: width, height: height, format: .rg32Float)
            let seedB = try pool.computeTarget(key: call.glowKey + ":jfa1", width: width, height: height, format: .rg32Float)
            try dispatchInk("kernelInkSeed", textures: [core, seedA], bytes: nil, encoder: encoder)
            // Reach: where the falloff is spent (6 e-folds, 3.5 sigmas or the linear end; the tail is 3x wider).
            let extent: Float = (call.contour == 1 ? 3.5 : (call.contour == 2 ? 1 : 6)) * (call.tail > 0 ? 3 : 1)
            let reach = (call.size * extent + call.spread) * pixelScale + 2
            var step = 1
            while Float(step) < reach, step < max(width, height) { step *= 2 }
            var steps: [Int] = []
            while step >= 1 { steps.append(step); step /= 2 }
            steps.append(1)
            var read = seedA
            var write = seedB
            for jump in steps {
                var value = Int32(jump)
                try dispatchInk("kernelInkJumpFlood", textures: [read, write], bytes: Data(bytes: &value, count: 4), encoder: encoder)
                swap(&read, &write)
            }
            let glow = try pool.computeTarget(key: call.glowKey, width: width, height: height)
            var params = SIMD4<Float>(call.size * pixelScale, call.spread * pixelScale, call.contour, call.tail)
            try dispatchInk("kernelHaloGlow", textures: [core, read, glow], bytes: Data(bytes: &params, count: 16), encoder: encoder)
        }
    }

    /// One ink-field dispatch: textures in order, `bytes` at buffer(0), grid = the last texture.
    private func dispatchInk(_ name: String, textures: [MTLTexture], bytes: Data?, encoder: MTLComputeCommandEncoder) throws {
        guard let destination = textures.last else {
            throw LumenEngineError.commandBuffer("Ink field dispatch has no texture.")
        }
        encoder.setComputePipelineState(try pipelines.compute(name: name))
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(texture, index: index)
        }
        if let bytes {
            bytes.withUnsafeBytes { raw in
                encoder.setBytes(raw.baseAddress!, length: raw.count, index: 0)
            }
        }
        dispatchGrid(encoder, width: destination.width, height: destination.height)
    }

    /// One bloom-chain dispatch: textures in order, params at buffer(0), grid = the last texture.
    private func dispatchBloom(
        _ name: String,
        textures: [MTLTexture],
        params: inout BloomChainParams,
        encoder: MTLComputeCommandEncoder
    ) throws {
        guard let destination = textures.last else {
            throw LumenEngineError.commandBuffer("Bloom chain dispatch has no texture.")
        }
        encoder.setComputePipelineState(try pipelines.compute(name: name))
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(texture, index: index)
        }
        encoder.setBytes(&params, length: MemoryLayout<BloomChainParams>.stride, index: 0)
        dispatchGrid(encoder, width: destination.width, height: destination.height)
    }

    /// One blur-kit dispatch. Weights go to buffer(0) and params to buffer(1); with no weights the
    /// params go to buffer(0) (the extract kernel). The grid is the last texture's size.
    private func dispatchKit(
        _ name: String,
        textures: [MTLTexture],
        weights: [Float]?,
        params: BlurKitParams,
        encoder: MTLComputeCommandEncoder
    ) throws {
        guard let destination = textures.last else {
            throw LumenEngineError.commandBuffer("Blur kit dispatch has no texture.")
        }
        encoder.setComputePipelineState(try pipelines.compute(name: name))
        for (index, texture) in textures.enumerated() {
            encoder.setTexture(texture, index: index)
        }
        var block = params
        if var taps = weights {
            encoder.setBytes(&taps, length: taps.count * MemoryLayout<Float>.stride, index: 0)
            encoder.setBytes(&block, length: MemoryLayout<BlurKitParams>.stride, index: 1)
        } else {
            encoder.setBytes(&block, length: MemoryLayout<BlurKitParams>.stride, index: 0)
        }
        dispatchGrid(encoder, width: destination.width, height: destination.height)
    }

    /// One grid thread per texel. Non-uniform threadgroups cut the edge groups to fit, so no thread falls outside.
    private func dispatchGrid(_ encoder: MTLComputeCommandEncoder, width: Int, height: Int) {
        encoder.dispatchThreads(
            MTLSize(width: width, height: height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
    }

    /// One compute encoder for a run of dependent dispatches (the jump flood, the blur passes). The default
    /// dispatch type is serial, and the pool's textures are hazard-tracked, so each dispatch sees the writes of
    /// the one before it.
    private func withComputeEncoder(
        _ commandBuffer: MTLCommandBuffer,
        _ label: String,
        _ body: (MTLComputeCommandEncoder) throws -> Void
    ) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw LumenEngineError.commandBuffer("\(label) encoder was not created.")
        }
        defer { encoder.endEncoding() }
        try body(encoder)
    }

    private func resolveTarget(_ key: String?, destination: MTLTexture, shaderWrite: Bool) throws -> MTLTexture {
        if let key {
            return try pool.renderTarget(key: key, shaderWrite: shaderWrite)
        }
        return destination
    }

    private func textureForRead(_ key: String, shaderWrite: Bool) throws -> MTLTexture {
        if let media = pool.mediaTexture(key: key) {
            return media
        }
        if let compute = pool.computeTexture(key: key) {
            return compute
        }
        return try pool.renderTarget(key: key, shaderWrite: shaderWrite)
    }

    private func renderEncoder(target: MTLTexture, commandBuffer: MTLCommandBuffer, clear: Bool) -> MTLRenderCommandEncoder? {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = clear ? .clear : .load
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        return commandBuffer.makeRenderCommandEncoder(descriptor: pass)
    }

    private func prepareMedia(_ jobs: [MediaJob], width: Int, height: Int) throws {
        frameMediaPending = false
        lastFrameVectorShapes = 0
        vectorShapes = [:]
        textBoxByKey = [:]
        if waitsForMedia {
            try prepareTogether(jobs, width: width, height: height)
        }
        let profiling = PassExecutor.profileMode != nil
        for job in jobs {
            let jobStart = Date()
            try prepare(job, width: width, height: height)
            if profiling {
                let line = String(format: "%7.1f ms    media %@\n", Date().timeIntervalSince(jobStart) * 1000, job.profileName)
                FileHandle.standardError.write(Data(line.utf8))
            }
        }
    }

    /// Puts the texture of one media job in the pool, under the job's key.
    private func prepare(_ job: MediaJob, width: Int, height: Int) throws {
        switch job {
        case .image(let key, let url):
            try prepareImage(key: key, url: url)
        case .text(let key, let spec):
            try prepareText(key: key, spec: spec, width: width, height: height)
        case .bannerMask(let key, _, _, _):
            try prepareMask(job, key: key, width: width, height: height)
        case .filmLut(let key):
            pool.storeMedia(try cachedFilmLUT(label: key), key: key)
        case .clearPixel(let key):
            pool.storeMedia(try sharedClear(), key: key)
        case .sdf(let key, let url):
            try prepareField(key: key, url: url)
        case .vector(let key, let url):
            try prepareVector(key: key, url: url)
        }
    }

    private func prepareImage(key: String, url: String) throws {
        if url.isEmpty {
            mediaWarnings.append("ImageTexture \(key) has an empty url.")
            pool.storeMedia(try sharedClear(), key: key)
            return
        }
        switch try cachedImage(url: url, label: key) {
        case .ready(let texture):
            pool.storeMedia(texture, key: key)
        case .pending:
            frameMediaPending = true
            pool.storeMedia(try sharedClear(), key: key)
        case .missing:
            mediaWarnings.append("ImageTexture \(key) did not load \(url).")
            pool.storeMedia(try sharedClear(), key: key)
        }
    }

    private func prepareText(key: String, spec: TextSpec, width: Int, height: Int) throws {
        let design = designHeight
        let texture = try sizedRaster(family: "text|\(spec.hashValue)|\(design)", width: width, height: height, label: key) {
            TextRaster.bytes(spec, width: width, height: height, designHeight: design)
        }
        guard let texture else {
            throw LumenEngineError.readback("Text raster context failed.")
        }
        pool.storeMedia(texture, key: key)
        let boxKey = "text|\(spec.hashValue)|\(design)|\(width)x\(height)"
        let box: PixelBox?
        if let known = textBoxCache[boxKey] {
            box = known
        } else {
            box = TextRaster.bounds(spec, width: width, height: height, designHeight: design)
                .map { PixelBox(x0: $0.0, y0: $0.1, x1: $0.2, y1: $0.3) }
            if textBoxCache.count > 256 { textBoxCache.removeAll() }
            textBoxCache[boxKey] = .some(box)
        }
        if let box { textBoxByKey[key] = box }
    }

    private func prepareMask(_ job: MediaJob, key: String, width: Int, height: Int) throws {
        guard let work = rasterWork(job, width: width, height: height) else { return }
        if let texture = try sizedRaster(family: work.family, width: width, height: height, label: key, raster: work.make) {
            pool.storeMedia(texture, key: key)
        } else {
            mediaWarnings.append("Mask \(key) did not rasterize.")
            pool.storeMedia(try sharedClear(), key: key)
        }
    }

    /// Puts the outline buffers of an `.svg` Glass shape under the job's key (I-VEC-LIVE). While the shape loads, or when it
    /// did not load, the placeholder (no glass) stands in, so the same pipeline variant draws in every state.
    private func prepareVector(key: String, url: String) throws {
        switch MediaByteCache.shared.fetchVector(urlString: url, wait: waitsForMedia) {
        case .ready(let geometry):
            vectorShapes[key] = try context.vectorShapes.buffers(for: geometry, device: context.device)
            lastFrameVectorShapes += 1
        case .pending:
            frameMediaPending = true
            vectorShapes[key] = try context.vectorShapes.placeholder(device: context.device)
        case .missing:
            mediaWarnings.append("Vector shape \(key) did not load \(url).")
            vectorShapes[key] = try context.vectorShapes.placeholder(device: context.device)
        }
    }

    private func prepareField(key: String, url: String) throws {
        switch try cachedSDF(url: url, label: key) {
        case .ready(let texture):
            pool.storeMedia(texture, key: key)
        case .pending:
            frameMediaPending = true
            pool.storeMedia(try sharedEmptySDF(), key: key)
        case .missing:
            mediaWarnings.append("SDF \(key) did not load \(url).")
            pool.storeMedia(try sharedEmptySDF(), key: key)
        }
    }

    /// Rasters made by `prepareTogether`, by raster identity. `Sendable`: the state is behind a `Mutex`.
    private final class PreparedRasters: Sendable {
        private let bytes = Mutex<[String: [UInt8]]>([:])
        func store(_ value: [UInt8], for identity: String) { bytes.withLock { $0[identity] = value } }
        func take(_ identity: String) -> [UInt8]? { bytes.withLock { $0.removeValue(forKey: identity) } }
    }

    /// One canvas-size raster (a text or a banner mask) and the cache names it is stored under.
    private struct RasterWork: Sendable {
        var identity: String
        var family: String
        var label: String
        var make: @Sendable () -> [UInt8]?
    }

    /// The raster of a text or mask job. nil for the other job kinds.
    private func rasterWork(_ job: MediaJob, width: Int, height: Int) -> RasterWork? {
        let design = designHeight
        switch job {
        case .text(let key, let spec):
            let family = "text|\(spec.hashValue)|\(design)"
            return RasterWork(identity: "\(family)|\(width)x\(height)", family: family, label: key) {
                TextRaster.bytes(spec, width: width, height: height, designHeight: design)
            }
        case .bannerMask(let key, let markup, let grow, let rotation):
            let family = "mask|\(grow)|\(rotation)|\(markup.hashValue)"
            return RasterWork(identity: "\(family)|\(width)x\(height)", family: family, label: key) {
                BannerMask.raster(markup: markup, grow: grow, rotation: rotation, width: width, height: height)
            }
        default:
            return nil
        }
    }

    /// The rasters of `jobs` that the shared texture cache does not have, each once.
    private func pendingRasters(_ jobs: [MediaJob], width: Int, height: Int) -> [RasterWork] {
        var seen: Set<String> = []
        return jobs.compactMap { rasterWork($0, width: width, height: height) }.filter {
            seen.insert($0.identity).inserted && context.mediaTextures.texture("raster|\($0.identity)") == nil
        }
    }

    private func needsPhoto(_ url: String, maxEdge: Int) -> Bool {
        guard !url.isEmpty, let token = MediaByteCache.shared.imageKey(urlString: url, maxEdge: maxEdge) else { return false }
        return imageTexture(token) == nil
    }

    private func needsVector(_ url: String) -> Bool {
        guard !url.isEmpty, let key = MediaByteCache.shared.vectorKey(urlString: url) else { return false }
        return !MediaByteCache.shared.hasVector(key: key)
    }

    private func needsField(_ url: String) -> Bool {
        guard !url.isEmpty, let token = MediaByteCache.shared.fieldKey(urlString: url) else { return false }
        return context.mediaTextures.texture("sdf|\(token)") == nil
    }

    /// One decode for each photo of `jobs` that has no texture yet, and one more that makes the shape fields.
    /// The fields share one GPU compiler, so they run one after another, beside the photos and rasters.
    private func pendingDecodes(_ jobs: [MediaJob]) -> [@Sendable () -> Void] {
        let maxEdge = effectiveMaxEdge
        var photos: Set<String> = [], fields: Set<String> = [], vectors: Set<String> = []
        for job in jobs {
            switch job {
            case .image(_, let url) where needsPhoto(url, maxEdge: maxEdge): photos.insert(url)
            case .sdf(_, let url) where needsField(url): fields.insert(url)
            case .vector(_, let url) where needsVector(url): vectors.insert(url)
            default: break
            }
        }
        var work = photos.sorted().map { url in
            { MediaByteCache.shared.preloadImage(urlString: url, maxEdge: maxEdge) } as @Sendable () -> Void
        }
        // An outline is built on the CPU from the SVG: each one runs beside the photos.
        for url in vectors.sorted() {
            work.append { MediaByteCache.shared.preloadVector(urlString: url) }
        }
        let ordered = fields.sorted()
        if !ordered.isEmpty {
            work.append { ordered.forEach { MediaByteCache.shared.preloadSDF(urlString: $0) } }
        }
        return work
    }

    /// Stills, exports and warm frames wait for all media. This does the slow parts at the same time, on all
    /// cores: each photo decode, the shape fields, and each text and mask raster that no cache has. Before,
    /// only the photos ran together, and every raster ran after them, one at a time, on this thread.
    /// - Ensures: the same bytes reach the same cache keys as the one-at-a-time path (I-REN-4); the loop in
    ///   `prepareMedia` then finds each photo, field and raster ready. At most `rasterBatch` rasters are in
    ///   memory at once (a 4K raster is 33 MB).
    private func prepareTogether(_ jobs: [MediaJob], width: Int, height: Int) throws {
        let decodes = pendingDecodes(jobs)
        let rasters = pendingRasters(jobs, width: width, height: height)
        guard decodes.count + rasters.count > 1 else { return }
        let shared = context.mediaTextures
        let prepared = PreparedRasters()
        var next = 0
        repeat {
            let batch = Array(rasters[next..<min(next + Self.rasterBatch, rasters.count)])
            // The photo and field decodes ride with the first batch of rasters.
            let work = (next == 0 ? decodes : []) + batch.map { raster in
                { if let bytes = raster.make() { prepared.store(bytes, for: raster.identity) } } as @Sendable () -> Void
            }
            DispatchQueue.concurrentPerform(iterations: work.count) { work[$0]() }
            for raster in batch {
                guard let bytes = prepared.take(raster.identity) else { continue }
                let texture = try uploads.uploadBytes(bytes, width: width, height: height, label: raster.label)
                shared.store(texture, key: "raster|\(raster.identity)", family: "raster|\(raster.family)")
            }
            next += batch.count
        } while next < rasters.count
    }

    private static let rasterBatch = 8

    /// `SHADER_PROFILE`, read once. `ProcessInfo.environment` builds a dictionary of the whole environment on each
    /// call, and a frame asked for it four times or more.
    static let profileMode = ProcessInfo.processInfo.environment["SHADER_PROFILE"]

    /// Rasters the text of a coming frame on the upload queue, so the frame that shows it (a clock turning over) finds
    /// the texture in the cache. Nothing happens for a raster that exists or is already being made.
    func prefetchMedia(_ jobs: [MediaJob], width: Int, height: Int) {
        let design = designHeight
        let shared = context.mediaTextures
        for case .text(let key, let spec) in jobs {
            let family = "text|\(spec.hashValue)|\(design)"
            let identity = "\(family)|\(width)x\(height)"
            if shared.texture("raster|\(identity)") != nil { continue }
            uploads.start("raster|\(identity)") { uploads in
                if let texture = TextRaster.bytes(spec, width: width, height: height, designHeight: design)
                    .flatMap({ try? uploads.uploadBytes($0, width: width, height: height, label: key) }) {
                    shared.store(texture, key: "raster|\(identity)", family: "raster|\(family)")
                }
            }
        }
    }

    private enum CachedMedia {
        case ready(MTLTexture)
        case pending
        case missing
    }

    private func cachedImage(url: String, label: String) throws -> CachedMedia {
        guard let token = MediaByteCache.shared.imageKey(urlString: url, maxEdge: effectiveMaxEdge) else {
            return .missing
        }
        if let texture = imageTexture(token) {
            return .ready(texture)
        }
        let maxEdge = effectiveMaxEdge
        if !waitsForMedia {
            // Live: decode, copy and build the mip chain on a background queue; the frame shows the
            // photo once it is ready (and nothing stalls the render thread meanwhile).
            let shared = context.mediaTextures
            uploads.start("image|\(token)") { uploads in
                let result = MediaByteCache.shared.fetchImage(urlString: url, maxEdge: maxEdge, wait: true)
                if case .ready(let decoded) = result,
                   let texture = try? uploads.uploadMipped(decoded.rgba, width: decoded.width, height: decoded.height, label: label) {
                    shared.store(texture, key: "image|\(token)", family: "image|\(url)")
                }
            }
            if MediaByteCache.shared.isFailedImage(urlString: url, maxEdge: maxEdge) { return .missing }
            // A new decode size (the canvas grew or shrank) shows the old texture until it is ready.
            return context.mediaTextures.newest(family: "image|\(url)").map { .ready($0) } ?? .pending
        }
        switch MediaByteCache.shared.fetchImage(urlString: url, maxEdge: maxEdge, wait: true) {
        case .ready(let decoded):
            let texture = try uploads.uploadMipped(decoded.rgba, width: decoded.width, height: decoded.height, label: label)
            storeImageTexture(texture, token: token, url: url)
            return .ready(texture)
        case .pending:
            return .pending
        case .missing:
            return .missing
        }
    }

    /// Photos are shared by every renderer on the device, so a scene opened again, or a scene whose
    /// preview was drawn, finds its photos uploaded with their mip chains.
    private func imageTexture(_ token: String) -> MTLTexture? {
        context.mediaTextures.texture("image|\(token)")
    }

    private func storeImageTexture(_ texture: MTLTexture, token: String, url: String) {
        context.mediaTextures.store(texture, key: "image|\(token)", family: "image|\(url)")
    }

    /// A raster at canvas size (text, banner mask). Export and stills raster the exact size before
    /// the frame. A live frame that already has this family at another size shows that texture (it
    /// samples in UV, so it is only softer for a moment) and rasters the new size through `MediaUploads`.
    /// So a resize never runs Core Text or Core Graphics at full size on the render thread.
    private func sizedRaster(
        family: String,
        width: Int,
        height: Int,
        label: String,
        raster: @escaping @Sendable () -> [UInt8]?
    ) throws -> MTLTexture? {
        let identity = "\(family)|\(width)x\(height)"
        let shared = context.mediaTextures
        if let cached = shared.texture("raster|\(identity)") { return cached }
        let latest = shared.newest(family: "raster|\(family)")
        if !waitsForMedia, let latest {
            uploads.start("raster|\(identity)") { uploads in
                if let texture = raster().flatMap({ try? uploads.uploadBytes($0, width: width, height: height, label: label) }) {
                    shared.store(texture, key: "raster|\(identity)", family: "raster|\(family)")
                }
            }
            return latest
        }
        guard let bytes = raster() else { return nil }
        let texture = try uploads.uploadBytes(bytes, width: width, height: height, label: label)
        shared.store(texture, key: "raster|\(identity)", family: "raster|\(family)")
        return texture
    }

    private func cachedSDF(url: String, label: String) throws -> CachedMedia {
        if url.isEmpty {
            return .ready(try sharedEmptySDF())
        }
        guard let token = MediaByteCache.shared.fieldKey(urlString: url) else {
            return .missing
        }
        if let texture = context.mediaTextures.texture("sdf|\(token)") {
            return .ready(texture)
        }
        switch MediaByteCache.shared.fetchField(urlString: url, wait: waitsForMedia) {
        case .ready(let field):
            let texture = try pool.makeDataTexture(width: field.width, height: field.height, format: .r32Float, label: label)
            field.values.withUnsafeBytes { raw in
                texture.replace(
                    region: MTLRegionMake2D(0, 0, field.width, field.height),
                    mipmapLevel: 0,
                    withBytes: raw.baseAddress!,
                    bytesPerRow: field.width * 4
                )
            }
            context.mediaTextures.store(texture, key: "sdf|\(token)")
            return .ready(texture)
        case .pending:
            return .pending
        case .missing:
            return .missing
        }
    }

    private func cachedFilmLUT(label: String) throws -> MTLTexture {
        if let filmLUT { return filmLUT }
        let texture = try uploadFilmLut(key: label)
        filmLUT = texture
        return texture
    }

    private func sharedClear() throws -> MTLTexture {
        if let clearPixel { return clearPixel }
        let texture = try clearTexture(key: "media-clear")
        clearPixel = texture
        return texture
    }

    private func sharedEmptySDF() throws -> MTLTexture {
        if let emptySDF { return emptySDF }
        let texture = try pool.makeDataTexture(width: 1, height: 1, format: .r32Float, label: "sdf-empty")
        var outside: Float = 1
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &outside, bytesPerRow: 4)
        emptySDF = texture
        return texture
    }

    /// 10 stocks, each a 289 x 17 RGBA8 atlas, stacked. rgba8Unorm so the LUT sample stays encoded.
    private func uploadFilmLut(key: String) throws -> MTLTexture {
        guard let url = Bundle.module.url(forResource: "FilmStockLuts", withExtension: "bin"),
              let data = try? Data(contentsOf: url),
              data.count == 289 * 170 * 4 else {
            mediaWarnings.append("FilmStock LUT resource is missing.")
            return try clearTexture(key: key)
        }
        let texture = try pool.makeUploadTexture(width: 289, height: 170, label: key)
        data.withUnsafeBytes { raw in
            texture.replace(
                region: MTLRegionMake2D(0, 0, 289, 170),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: 289 * 4
            )
        }
        return texture
    }

    private func clearTexture(key: String) throws -> MTLTexture {
        let texture = try pool.makeUploadTexture(width: 1, height: 1, label: key)
        let pixel: [UInt8] = [0, 0, 0, 0]
        pixel.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: 4)
        }
        return texture
    }

    private func float16(_ bytes: [UInt8], _ offset: Int) -> Float {
        let bits = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        let sign: Float = (bits & 0x8000) == 0 ? 1 : -1
        let exponent = Int((bits & 0x7c00) >> 10)
        let fraction = Int(bits & 0x03ff)
        if exponent == 0 {
            return sign * Float(fraction) / 1024 * exp2(-14)
        }
        if exponent == 31 {
            return fraction == 0 ? sign * Float.infinity : Float.nan
        }
        let mantissa = 1 + Float(fraction) / 1024
        return sign * mantissa * exp2(Float(exponent - 15))
    }
}

private extension MediaJob {
    /// The job's kind and key, for the `SHADER_PROFILE` listing.
    var profileName: String {
        switch self {
        case .image(let key, _): return "image \(key)"
        case .text(let key, _): return "text \(key)"
        case .filmLut(let key): return "filmLut \(key)"
        case .clearPixel(let key): return "clear \(key)"
        case .sdf(let key, _): return "sdf \(key)"
        case .vector(let key, _): return "vector \(key)"
        case .bannerMask(let key, _, _, _): return "mask \(key)"
        }
    }
}
