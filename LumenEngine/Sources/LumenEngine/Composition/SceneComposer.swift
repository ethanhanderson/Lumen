import Synchronization
import Foundation
import Metal
import simd

struct DrawCall: Equatable {
    var targetKey: String?
    var entry: String
    var reads: [String]
    var uniforms: NodeUniforms
    var label: String
    /// Scene node `type`. PassExecutor keys simulation history on it.
    var component: String = ""
    /// Scene node id. Unique per draw, so one sim node owns one history.
    var nodeID: String = ""
    /// Extra float4 block at `[[buffer(1)]]` (BindSlot.extendedUniforms). Empty = not bound.
    var extended: [SIMD4<Float>] = []
    /// When set, the pass writes a result that depends only on this key and the canvas size (not on
    /// any input). The executor draws it once and reuses the texture until the key or size changes.
    var cacheKey: String?
    /// Media key of the live outline a vector Glass reads (`MediaJob.vector`, I-VEC-LIVE). The executor binds its buffers
    /// at `[[buffer(2...6)]]` and uses the vector pipeline variant. nil: the draw has no outline.
    var vectorKey: String?
}

struct BlendCall: Equatable {
    var targetKey: String?
    var sources: [String]
    var label: String
}

/// The compute blur families in gpu/kit/blur.ts.
enum BloomMode: Equatable {
    /// withBloomCompute: bloomExtractSoftKnee + variable-shape Gaussian at aspectAwareComputeRes.
    case variableShape
    /// createGaussianBlurCompute defaults: 1024x640, truncated weights, no extract.
    case truncatedGaussian
}

/// A compute blur pass. `radius` is in input (canvas) pixels. `threshold` is read by `.variableShape`.
struct BloomCall: Equatable {
    var sourceKey: String
    var targetKey: String
    var threshold: Float
    var radius: Float
    var mode: BloomMode
    var label: String
}

/// A mip-chain bloom (native Bloom): prefilter at half the design size, 13-tap steps down, tent steps
/// up mixed by `scatter`. `threshold` 0 with `karis` false is the mist (diffusion) chain.
struct BloomChainCall: Equatable {
    var sourceKey: String
    var targetKey: String
    var threshold: Float
    var knee: Float
    var scatter: Float
    var karis: Bool
    var label: String
}

/// TextTexture ink field: a copy of the child layer (premultiplied, I-REN-7), its strokes offset by
/// `weight` and shaken by `roughness` through a jump-flood distance field (when either is not 0),
/// with an edge ramp `softness` wide, then blurred by `spread` (when > 0). Sizes are in design (canvas) pixels; the executor scales them.
struct InkFieldCall: Equatable {
    var sourceKey: String
    var targetKey: String
    var weight: Float
    var roughness: Float
    var roughnessScale: Float
    var softness: Float
    var spread: Float
    var grainEdge: Float = 0
    var grainSize: Float = 1
    var animated: Bool
    var fps: Float
    var seed: Float
    var label: String
}

/// Halation fields: `coreKey` = the source layer Gaussian-softened by `softness`;
/// `glowKey` = the outer-glow falloff from the core's edge (jump-flood distance). Sizes in canvas px.
struct HaloFieldCall: Equatable {
    var sourceKey: String
    var coreKey: String
    var glowKey: String
    var softness: Float
    var size: Float
    var spread: Float
    var contour: Float
    var tail: Float
    var label: String
}

enum IRStep: Equatable {
    case draw(DrawCall)
    case blend(BlendCall)
    case bloom(BloomCall)
    case bloomChain(BloomChainCall)
    case inkField(InkFieldCall)
    case haloField(HaloFieldCall)

    var reads: [String] {
        switch self {
        case .draw(let call): return call.reads
        case .blend(let call): return call.sources
        case .bloom(let call): return [call.sourceKey]
        case .bloomChain(let call): return [call.sourceKey]
        case .inkField(let call): return [call.sourceKey]
        case .haloField(let call): return [call.sourceKey]
        }
    }

    var target: String? {
        switch self {
        case .draw(let call): return call.targetKey
        case .blend(let call): return call.targetKey
        case .bloom(let call): return call.targetKey
        case .bloomChain(let call): return call.targetKey
        case .inkField(let call): return call.targetKey
        case .haloField(let call): return call.glowKey
        }
    }
}

extension IRStep {
    /// The pipelines `PassExecutor.encode` asks the `PipelineCache` for when it runs this step. `PipelineCache.prewarm`
    /// compiles them when a scene loads. A pass that has a target key draws into a pooled texture of `rttFormat`.
    /// A pass without one draws into the destination, whose format the scene does not know: `destinationFormats` lists the candidates.
    /// A key that the executor does not request costs one compile. A key that is missing costs one compile on the render
    /// thread, so `PipelinePrewarmTests` renders library scenes and counts those.
    func pipelineKeys(rttFormat: MTLPixelFormat, destinationFormats: [MTLPixelFormat]) -> [PipelineKey] {
        func fragments(entry: String, targetKey: String?, blend: Bool, vectorShape: Bool = false) -> [PipelineKey] {
            let formats = targetKey == nil ? destinationFormats : [rttFormat]
            return formats.map { .render(entry: entry, format: $0, blend: blend, vectorShape: vectorShape) }
        }
        switch self {
        case .draw(let call):
            var keys = fragments(entry: call.entry, targetKey: call.targetKey, blend: false, vectorShape: call.vectorKey != nil)
            if SimulationHistory.catalog[call.component] != nil {
                keys += Self.kernelKeys(["kernelHistory_\(call.component)", "kernelClearTexture"])
            }
            return keys
        case .blend(let call):
            return fragments(entry: "fragment_Blit", targetKey: call.targetKey, blend: true)
        case .bloom(let call):
            return Self.kernelKeys(call.mode == .variableShape
                ? ["kernelBloomExtractSoftKnee", "kernelVariableBlurH", "kernelVariableBlurV"]
                : ["kernelGaussianFixedH", "kernelGaussianFixedV"])
        case .bloomChain:
            return Self.kernelKeys(["kernelBloomPrefilter", "kernelBloomDownsample", "kernelBloomUpsample"])
        case .inkField(let call):
            return Self.kernelKeys(Self.inkKernels(call))
        case .haloField:
            return Self.kernelKeys(["kernelInkBlur", "kernelInkSeed", "kernelInkJumpFlood", "kernelHaloGlow"])
        }
    }

    private static func kernelKeys(_ names: [String]) -> [PipelineKey] {
        names.map { .compute(name: $0) }
    }

    /// The kernels `PassExecutor.encodeInkField` dispatches: the offset chain when a distance is asked for, then the blur.
    private static func inkKernels(_ call: InkFieldCall) -> [String] {
        var names: [String] = []
        if call.weight != 0 || call.roughness > 0 || call.grainEdge > 0 || call.softness > 0 {
            names += ["kernelInkSeed", "kernelInkJumpFlood", "kernelInkOffset"]
        }
        if call.spread > 0 { names.append("kernelInkBlur") }
        return names
    }
}

extension CompositionIR {
    /// Every pipeline the steps need, each once, in step order. Pure: it reads the steps only.
    func pipelineKeys(rttFormat: MTLPixelFormat, destinationFormats: [MTLPixelFormat]) -> [PipelineKey] {
        var seen: Set<PipelineKey> = []
        var keys: [PipelineKey] = []
        for step in steps {
            for key in step.pipelineKeys(rttFormat: rttFormat, destinationFormats: destinationFormats) where seen.insert(key).inserted {
                keys.append(key)
            }
        }
        return keys
    }
}

enum MediaJob {
    case image(key: String, url: String)
    case text(key: String, spec: TextSpec)
    case filmLut(key: String)
    case clearPixel(key: String)
    /// A 512×512 SVG signed-distance field (.bin). An empty url is a 1×1 outside value.
    case sdf(key: String, url: String)
    /// The live outline of an `.svg` Glass shape (I-VEC-LIVE): no texture, `VectorShapeBuffers` bound as buffers.
    case vector(key: String, url: String)
    /// Alpha raster of an inline SVG placed by the banner ink rule, at canvas size (`BannerMask`).
    case bannerMask(key: String, markup: String, grow: Double, rotation: Double)
}

struct CompositionIR {
    var steps: [IRStep]
    var media: [MediaJob]
    var unknownComponents: [String]
    var sdfGaps: [String]
}

enum SceneComposer {
    /// `appliesToneMap` false leaves the canvas tone map (ACES) to the output stage, so the frame stays
    /// scene-referred (see `ShaderRenderer.appliesSceneToneMap`).
    static func compose(_ document: SceneDocument, appliesToneMap: Bool = true) throws -> CompositionIR {
        // The tree is walked by recursion, three frames per level, and a scene can be 30 levels deep (glass over
        // glass over a photo group, text layers nested in fringes). A Debug build needs more than the 512 KB of a
        // dispatch or Swift concurrency thread, so such a thread hands the walk to one with a large stack.
        if pthread_get_stacksize_np(pthread_self()) < 6 * 1024 * 1024 {
            // The big-stack thread writes the result; this thread reads it after `done`.
            let outcome = Mutex<Result<CompositionIR, Error>?>(nil)
            let done = DispatchSemaphore(value: 0)
            let thread = Thread {
                let result = Result { try composeOnThisThread(document, appliesToneMap: appliesToneMap) }
                outcome.withLock { $0 = result }
                done.signal()
            }
            thread.stackSize = 64 * 1024 * 1024
            thread.qualityOfService = .userInitiated
            thread.start()
            done.wait()
            return try outcome.withLock { $0 }!.get()
        }
        return try composeOnThisThread(document, appliesToneMap: appliesToneMap)
    }

    private static func composeOnThisThread(_ document: SceneDocument, appliesToneMap: Bool) throws -> CompositionIR {
        var state = ComposeState()
        state.fonts = document.assets?.fonts ?? [:]
        if appliesToneMap, document.canvas?.toneMapping?.lowercased() == "aces" {
            // The library applies the curve to the final linear color (composer.ts final-pass tail).
            // The Live and Service scenes use it, and the glass highlights and tints pass through it.
            if let key = emit(document.root, isRoot: false, state: &state) {
                state.steps.append(.draw(DrawCall(
                    targetKey: nil,
                    entry: "fragment_ToneMapAces",
                    reads: [key],
                    uniforms: NodeUniforms(),
                    label: "ToneMap:aces",
                    nodeID: "tonemap:aces"
                )))
            }
        } else {
            _ = emit(document.root, isRoot: true, state: &state)
        }
        try validate(state.steps)
        return CompositionIR(
            steps: state.steps,
            media: state.media,
            unknownComponents: state.unknown,
            sdfGaps: state.sdfGaps
        )
    }

    /// True when the component samples a child texture.
    static func readsChild(type: String) -> Bool {
        if let spec = GeneratedPorts.spec(named: type) {
            return spec.readsChild
        }
        guard let kind = ComponentRegistry.kind(named: type) else {
            return false
        }
        return readsChildren(kind)
    }

    private static func validate(_ steps: [IRStep]) throws {
        var written: Set<String> = []
        for step in steps {
            if let target = step.target, step.reads.contains(target) {
                throw LumenEngineError.hazard("A pass reads its own output \(target).")
            }
            // A render target is recycled after its last reader, so a read of a key nothing wrote yet would
            // see another node's pixels.
            for key in step.reads where key.hasPrefix("rtt:") && !written.contains(key) {
                throw LumenEngineError.hazard("A pass reads \(key) before any pass wrote it.")
            }
            if let target = step.target { written.insert(target) }
            // The halo step writes two textures; `target` names the glow, so also mark the core.
            if case .haloField(let call) = step { written.insert(call.coreKey) }
        }
    }

    /// The Group that stands in for a node whose `enabled` prop is off (a number below 0.5, or `false`).
    /// It keeps the node's id, children, `opacity` and `transform`, and drops its effect and filters.
    /// nil when the node is enabled (no `enabled` prop counts as on).
    static func disabledPassthrough(_ node: SceneNode) -> SceneNode? {
        let off: Bool
        switch node.props?["enabled"] {
        case .number(let value)?: off = value < 0.5
        case .bool(let value)?: off = !value
        default: off = false
        }
        guard off else { return nil }
        var props: [String: JSONValue] = [:]
        if let opacity = node.props?["opacity"] { props["opacity"] = opacity }
        if let transform = node.props?["transform"] { props["transform"] = transform }
        var group = node
        group.type = "Group"
        group.props = props
        group.filters = nil
        return group
    }

    /// A node with an inline SVG mask in `ink` placement draws, then its alpha is scaled by the
    /// mask raster (library `kit/mask.ts`: target alpha x mask alpha). Other masks are not applied here.
    private static func emit(_ node: SceneNode, isRoot: Bool, state: inout ComposeState) -> String? {
        // An already rendered layer handed to a filter as its input (see `applyFilters`).
        if node.type == layerNodeType, case .string(let key)? = node.props?["key"] { return key }
        // Library `opacity` on any node. A node at 0 draws nothing, so its whole subtree is dropped
        // (no passes, no render targets); its photos are still registered so they are decoded and
        // uploaded before the fade reaches them. Between 0 and 1 the result's alpha is scaled.
        let fade = layerFade(of: node, isRoot: isRoot)
        if fade <= 0.0005 {
            registerPhotos(in: node, state: &state)
            return nil
        }
        // `enabled` below 0.5 (a keyframeable switch, like an effect switch in a compositor) turns the
        // node into a plain Group: its children still draw; its own effect and filters cost nothing.
        if !isRoot, node.type != "Group", let passthrough = disabledPassthrough(node) {
            return emit(passthrough, isRoot: false, state: &state)
        }
        var result = emitMasked(node, isRoot: isRoot, state: &state)
        // Filters run on the node's own layer. A Glass node applies them inside `emitNode`, to the glass
        // shape only; the result here already has them.
        if node.type != "Glass" { result = applyFilters(node.filters, to: result, state: &state) }
        // Library layer `transform` (scale / rotation / anchor / offset): the result is resampled at
        // the transformed UV. ImageTexture keeps its own offset and edge handling, so it is skipped.
        if !isRoot, node.type != "ImageTexture", let key = result,
           let transform = nodeTransform(node.props?["transform"]) {
            let moved = "\(key):xform"
            state.steps.append(.draw(DrawCall(
                targetKey: moved,
                entry: "fragment_NodeTransform",
                reads: [key],
                uniforms: transform,
                label: "Transform:\(key)",
                nodeID: "\(key):xform"
            )))
            result = moved
        }
        // The wipe runs last, after `transform`, so its edge stays fixed to the canvas (I-CMP-WIPE).
        result = applyWipe(node, isRoot: isRoot, to: result, state: &state)
        guard fade < 0.995, let key = result else { return result }
        var uniforms = NodeUniforms()
        uniforms.p0.x = fade
        let faded = "\(key):faded"
        state.steps.append(.draw(DrawCall(
            targetKey: faded,
            entry: "fragment_Opacity",
            reads: [key],
            uniforms: uniforms,
            label: "Opacity:\(key)",
            nodeID: "\(key):opacity"
        )))
        return faded
    }


    /// Library `opacity` clamped to 0...1; 0 also when the node's `wipe` hides the whole layer.
    private static func layerFade(of node: SceneNode, isRoot: Bool) -> Float {
        guard !isRoot else { return 1 }
        if let wipe = WipeSpec(node.props?["wipe"]), wipe.hidesAll { return 0 }
        guard case .number(let value)? = node.props?["opacity"] else { return 1 }
        return Float(min(max(value, 0), 1))
    }

    /// The `wipe` prop: a straight edge that hides one side of the layer (After Effects' Linear Wipe).
    private struct WipeSpec {
        var position: Float
        var angle: Float
        var feather: Float
        var hidesAll: Bool { position >= 0.9995 }
        var hidesNothing: Bool { position <= 0.0005 }

        init?(_ value: JSONValue?) {
            guard case .object(let w)? = value else { return nil }
            func num(_ key: String, _ fallback: Float) -> Float {
                if case .number(let v)? = w[key] { return Float(v) }
                return fallback
            }
            position = num("position", 0)
            angle = num("angle", 0)
            feather = num("feather", 2)
        }
    }

    /// Appends the `fragment_LinearWipe` step for a `wipe` prop strictly between 0 and 1.
    private static func applyWipe(
        _ node: SceneNode, isRoot: Bool, to result: String?, state: inout ComposeState
    ) -> String? {
        guard !isRoot, let key = result, let wipe = WipeSpec(node.props?["wipe"]), !wipe.hidesNothing else {
            return result
        }
        var uniforms = NodeUniforms()
        uniforms.p0 = SIMD4(wipe.position, wipe.angle * Float.pi / 180, wipe.feather, 0)
        let wiped = "\(key):wipe"
        state.steps.append(.draw(DrawCall(
            targetKey: wiped,
            entry: "fragment_LinearWipe",
            reads: [key],
            uniforms: uniforms,
            label: "Wipe:\(key)",
            nodeID: "\(key):wipe"
        )))
        return wiped
    }

    /// Node type of a layer that is already rendered. `props.key` is its texture key. Internal: the composer
    /// uses it to feed a layer to a filter, which reads its input from a child node like any other effect.
    private static let layerNodeType = "__Layer"

    /// Runs each filter, in order, on `key` (a layer). A filter is a single-input effect node; it gets the
    /// layer as its child. Returns the key of the last pass, or `key` when there are no filters.
    private static func applyFilters(_ filters: [SceneNode]?, to key: String?, state: inout ComposeState) -> String? {
        guard var current = key, let filters, !filters.isEmpty else { return key }
        for var filter in filters {
            filter.children = [SceneNode(type: layerNodeType, props: ["key": .string(current)])]
            if let next = emit(filter, isRoot: false, state: &state) { current = next }
        }
        return current
    }

    /// Uniforms for `fragment_NodeTransform`, or nil when the transform is the identity
    /// (`needsTransformation` in kit/uvTransform.ts). Edges default to transparent, as in the library.
    private static func nodeTransform(_ value: JSONValue?) -> NodeUniforms? {
        guard case .object(let t)? = value else { return nil }
        func num(_ key: String, _ fallback: Float) -> Float {
            if case .number(let v)? = t[key] { return Float(v) }
            return fallback
        }
        let scale = num("scale", 1), rotation = num("rotation", 0)
        let ox = num("offsetX", 0), oy = num("offsetY", 0)
        let ax = num("anchorX", 0.5), ay = num("anchorY", 0.5)
        if scale == 1, rotation == 0, ox == 0, oy == 0, ax == 0.5, ay == 0.5 { return nil }
        var edges: Float = 1
        if case .string(let name)? = t["edges"] {
            switch name {
            case "stretch": edges = 0
            case "mirror": edges = 2
            case "wrap": edges = 3
            default: edges = 1
            }
        }
        var uniforms = NodeUniforms()
        uniforms.p0 = SIMD4(max(scale, 0.0001), rotation, ox, oy)
        uniforms.p1 = SIMD4(ax, ay, edges, 0)
        return uniforms
    }

    /// Photos under a dropped node: upload them anyway (cached by key), so the first frame of a fade
    /// does not wait on a 6000 px decode.
    private static func registerPhotos(in node: SceneNode, state: inout ComposeState) {
        if node.type == "ImageTexture", let id = node.id, case .string(let url)? = node.props?["url"], !url.isEmpty {
            state.media.append(.image(key: "media:\(id)", url: url))
        }
        for child in node.children ?? [] { registerPhotos(in: child, state: &state) }
    }

    private static func emitMasked(_ node: SceneNode, isRoot: Bool, state: inout ComposeState) -> String? {
        let result = emitNode(node, isRoot: isRoot, state: &state)
        guard !isRoot, let key = result, let spec = MaskSpec.parse(node.props),
              case .svgMarkup(let markup) = spec.source,
              case .ink(let grow, let rotation) = spec.placement else { return result }
        let maskKey = "media:\(key):mask"
        state.media.append(.bannerMask(key: maskKey, markup: markup, grow: grow, rotation: rotation))
        var uniforms = NodeUniforms()
        uniforms.p0.x = Float(spec.type.rawValue)
        let masked = "\(key):masked"
        state.steps.append(.draw(DrawCall(
            targetKey: masked,
            entry: "fragment_MaskApply",
            reads: [key, maskKey],
            uniforms: uniforms,
            label: "Mask:\(key)",
            component: "Mask",
            nodeID: "\(key):mask"
        )))
        return masked
    }

    private static func emitNode(_ node: SceneNode, isRoot: Bool, state: inout ComposeState) -> String? {
        let id = node.id ?? "n\(state.nextID)"
        state.nextID += 1
        let props = Props(raw: node.props ?? [:])
        let kind = ComponentRegistry.kind(named: node.type)
        if kind == nil {
            state.unknown.append(node.type)
        }
        let drawKind = kind ?? .stub
        if let spec = GeneratedPorts.spec(named: node.type) {
            return emitGenerated(node, spec: spec, isRoot: isRoot, id: id, props: props, state: &state)
        }
        if drawKind == .stub {
            return appendDraw(
                entry: "fragment_Stub",
                isRoot: isRoot,
                id: id,
                reads: [],
                uniforms: NodeUniforms(color: debugColor(for: node.type)),
                label: node.type,
                state: &state
            )
        }

        if drawKind == .inkFringe {
            return emitInkFringe(node, isRoot: isRoot, id: id, props: props, state: &state)
        }

        var childKeys: [String] = []
        if readsChildren(drawKind) {
            if drawKind == .paper { state.underPaper += 1 }
            for child in node.children ?? [] {
                if let key = emit(child, isRoot: false, state: &state) {
                    childKeys.append(key)
                }
            }
            if drawKind == .paper { state.underPaper -= 1 }
        }

        let input = collapseChildren(childKeys, owner: id, kind: drawKind, state: &state)
        if drawKind == .group {
            let target = isRoot ? nil : "rtt:\(id)"
            state.steps.append(.blend(BlendCall(targetKey: target, sources: childKeys, label: "Group:\(id)")))
            return target
        }
        if readsChildren(drawKind), input == nil {
            return appendDraw(
                entry: "fragment_SolidColor",
                isRoot: isRoot,
                id: id,
                reads: [],
                uniforms: NodeUniforms(),
                label: "\(node.type)-empty",
                state: &state
            )
        }

        var reads: [String] = []
        if let input {
            reads.append(input)
        }
        var uniforms = NodeUniforms()
        var extended: [SIMD4<Float>] = []
        var glassVectorKey: String?
        var entry = entryName(drawKind)
        switch drawKind {
        case .solid:
            uniforms.color = props.color("color", "#5b18ca")
        case .image:
            let key = "media:\(id)"
            state.media.append(.image(key: key, url: props.string("url", "https://shaders.com/sample.jpg")))
            reads = [key]
            uniforms.p0.x = objectFit(props.string("objectFit", "fill"))
            var offsetX = props.number("offsetX", 0)
            var offsetY = props.number("offsetY", 0)
            var edges = props.string("edges", "transparent")
            if let transform = props.object("transform") {
                if case .number(let value) = transform["offsetX"] {
                    offsetX = Float(value)
                }
                if case .number(let value) = transform["offsetY"] {
                    offsetY = Float(value)
                }
                if case .string(let value) = transform["edges"] {
                    edges = value
                }
            }
            uniforms.p1.x = offsetX
            uniforms.p1.y = offsetY
            uniforms.p1.z = edges == "stretch" ? 1 : 0
        case .text:
            let key = "media:\(id)"
            state.media.append(.text(key: key, spec: TextSpec(props: props, fonts: state.fonts)))
            reads = [key]
        case .chromatic:
            uniforms.p0 = SIMD4(
                props.number("strength", 0.2),
                props.number("angle", 0),
                props.number("redOffset", -1),
                props.number("greenOffset", 0)
            )
            uniforms.p1.x = props.number("blueOffset", 1)
        case .dropShadow:
            uniforms.color = props.color("color", "#000000")
            uniforms.p0 = SIMD4(
                props.number("distance", 0.1),
                props.number("angle", 135),
                props.number("blur", 5),
                props.number("intensity", 0.5)
            )
            uniforms.p1.x = props.bool("cutout", false) ? 1 : 0
            if let input {
                let shadowH = "rtt:\(id):shadowH"
                state.steps.append(.draw(DrawCall(
                    targetKey: shadowH,
                    entry: "fragment_DropShadowH",
                    reads: [input],
                    uniforms: uniforms,
                    label: "DropShadowH:\(id)"
                )))
                reads = [shadowH, input]
            }
        case .lens:
            uniforms = lensUniforms(props)
        case .glass:
            let shape = glassShape(props, state: &state)
            let blur = props.number("blur", 0)
            let shapeMedia = glassShapeMedia(shape, id: id, state: &state)
            glassVectorKey = shapeMedia.vectorKey
            var hasFrost = false
            if let input, blur > 0 {
                // Glass/index.ts frostBlurCompute: createGaussianBlurCompute defaults, radius = blur × 2.
                let frost = "rtt:\(id):frost"
                state.steps.append(.bloom(BloomCall(
                    sourceKey: input,
                    targetKey: frost,
                    threshold: 0,
                    radius: blur * 2,
                    mode: .truncatedGaussian,
                    label: "GlassFrost:\(id)"
                )))
                reads = [input, frost] + shapeMedia.fieldReads
                hasFrost = true
            } else if let input {
                // texture(1) must be bound. The fragment reads it only when hasFrost is 1.
                reads = [input, input] + shapeMedia.fieldReads
            }
            uniforms = glassUniforms(props, shape: shape)
            extended = glassExtended(props, shape: shape, hasFrost: hasFrost)
            // With filters the glass is drawn as a layer of its own (lit color, coverage as alpha), the
            // filters run on that layer, and `fragment_GlassOver` puts it on the backdrop. The backdrop
            // never goes through a filter.
            if let filters = node.filters, !filters.isEmpty, let backdrop = input {
                let layer = appendDraw(
                    entry: "fragment_GlassLayer", isRoot: false, id: "\(id):layer", reads: reads,
                    uniforms: uniforms, label: "GlassLayer", component: node.type, extended: extended,
                    vectorKey: glassVectorKey, state: &state
                )
                let filtered = applyFilters(filters, to: layer, state: &state) ?? layer ?? backdrop
                var over = NodeUniforms()
                over.p0.x = props.bool("cutout", false) ? 1 : 0
                return appendDraw(
                    entry: "fragment_GlassOver", isRoot: isRoot, id: id, reads: [backdrop, filtered],
                    uniforms: over, label: "GlassOver", component: node.type, state: &state
                )
            }
        case .filmGrain:
            uniforms.p0 = SIMD4(
                props.number("strength", 0.5),
                props.number("bias", 2),
                props.bool("animated", false) ? 1 : 0,
                0
            )
            uniforms.p1 = SIMD4(
                state.underPaper > 0 ? 1 : 0,
                props.number("grainSize", 1.6),
                props.number("sharpness", 0),
                props.number("chroma", 0.28)
            )
            uniforms.p2 = SIMD4(
                props.number("scatter", 0),
                props.number("scatterSize", 1),
                props.number("fibers", 0),
                props.number("fiberScale", 6)
            )
            uniforms.p3 = SIMD4(props.number("mottle", 0), props.number("mottleScale", 40), props.number("scatterFlow", 0), 0)
            uniforms.color = props.color("fiberColor", "#ffffff")
        case .paper:
            uniforms.p0 = SIMD4(
                props.number("roughness", 0.3),
                props.number("grainScale", 1),
                props.number("displacement", 0.15),
                props.number("seed", 0)
            )
            // The paper pattern (brightness noise and fiber displacement) depends on the grain scale and
            // seed only, so it is drawn once into a field texture and each frame reads it.
            if let input {
                let field = "rtt:\(id):field"
                var fieldUniforms = NodeUniforms()
                fieldUniforms.p0 = uniforms.p0
                state.steps.append(.draw(DrawCall(
                    targetKey: field,
                    entry: "fragment_PaperField",
                    reads: [],
                    uniforms: fieldUniforms,
                    label: "PaperField:\(id)",
                    nodeID: "\(id):field",
                    cacheKey: "paper|\(uniforms.p0.y)|\(uniforms.p0.w)"
                )))
                reads = [input, field]
            }
        case .filmStock:
            let halation = props.number("halation", 0.4)
            let halationRadius = props.number("halationRadius", 28)
            uniforms.p0 = SIMD4(
                props.number("strength", 1),
                halation,
                halationRadius,
                props.number("weave", 0)
            )
            uniforms.p1.x = stockID(props.string("stock", "portrait400"))
            let lutKey = "media:filmstock-lut"
            state.media.append(.filmLut(key: lutKey))
            if let input, halation > 0 {
                let halationKey = "rtt:\(id):halation"
                state.steps.append(.bloom(BloomCall(
                    sourceKey: input,
                    targetKey: halationKey,
                    threshold: 0.62,
                    radius: halationRadius,
                    mode: .variableShape,
                    label: "FilmStockHalation:\(id)"
                )))
                reads = [input, halationKey, lutKey]
            } else if let input {
                let blackKey = "media:zero"
                state.media.append(.clearPixel(key: blackKey))
                reads = [input, blackKey, lutKey]
            }
        case .saturation, .vibrance:
            // One prop for both; the default leaves the layer unchanged (saturation 1, vibrance 0).
            uniforms.p0.x = props.number("intensity", drawKind == .saturation ? 1 : 0)
        case .watercolor:
            uniforms.p0 = SIMD4(
                props.number("radius", 3),
                props.number("bleed", 1),
                props.number("strength", 1),
                props.number("paper", 0.35)
            )
            uniforms.color = props.color("paperColor", "#fbf7ec")
        case .glow:
            uniforms.p0 = SIMD4(
                props.number("intensity", 1),
                props.number("threshold", 0.5),
                props.number("size", 25),
                0
            )
            // std/effects/blurs.ts bloom: size = 0 skips compute and passes the child through.
            if let input {
                if uniforms.p0.z != 0 {
                    let bloomKey = "rtt:\(id):bloom"
                    state.steps.append(.bloom(BloomCall(
                        sourceKey: input,
                        targetKey: bloomKey,
                        threshold: uniforms.p0.y,
                        radius: uniforms.p0.z,
                        mode: .variableShape,
                        label: "GlowBloom:\(id)"
                    )))
                    reads = [input, bloomKey]
                    entry = "fragment_GlowBloom"
                } else {
                    entry = "fragment_Blit"
                }
            }
        case .bloom:
            // Native diffusion bloom. Two chains: the thresholded glow and the unthresholded mist.
            let threshold = props.number("threshold", 0.45)
            let mist = props.number("mist", 0.35)
            uniforms.color = props.color("tint", "#fff0e0")
            uniforms.p0 = SIMD4(props.number("intensity", 1.3), mist, props.number("veil", 0.18), props.number("saturation", 1.15))
            uniforms.p1 = SIMD4(
                props.number("dispersion", 0.3),
                props.number("shoulder", 0.5),
                props.number("pulse", 0),
                props.number("pulseSpeed", 0.125)
            )
            if let input {
                let glowKey = "rtt:\(id):glow"
                state.steps.append(.bloomChain(BloomChainCall(
                    sourceKey: input,
                    targetKey: glowKey,
                    threshold: max(threshold, 0),
                    knee: max(threshold, 0.05) * min(max(props.number("knee", 0.6), 0), 1),
                    scatter: min(max(props.number("radius", 0.6), 0), 0.98),
                    karis: true,
                    label: "BloomGlow:\(id)"
                )))
                var mistKey = "media:zero"
                if mist > 0 || uniforms.p0.z > 0 {
                    mistKey = "rtt:\(id):mist"
                    state.steps.append(.bloomChain(BloomChainCall(
                        sourceKey: input,
                        targetKey: mistKey,
                        threshold: 0,
                        knee: 0,
                        scatter: min(max(props.number("mistRadius", 0.85), 0), 0.98),
                        karis: false,
                        label: "BloomMist:\(id)"
                    )))
                } else {
                    state.media.append(.clearPixel(key: mistKey))
                }
                reads = [input, glowKey, mistKey]
            }
        case .textTexture:
            // Native ink texture: offset and blur the child's coverage, re-cut it, texture the fill.
            let weight = props.number("weight", 0)
            let roughness = max(props.number("roughness", 0.6), 0)
            let spread = max(props.number("spread", 0), 0)
            let softness = max(props.number("softness", 0.6), 0)
            let animated = props.bool("animated", true)
            let fps = props.number("fps", 12)
            let seed = props.number("seed", 0)
            let grainEdge = max(props.number("grainEdge", 0), 0)
            let hasField = weight != 0 || roughness > 0 || grainEdge > 0 || softness > 0 || spread > 0
            uniforms.color = props.color("grainColor", "#fff3b0")
            uniforms.p0 = SIMD4(props.number("bleed", 0), softness, spread > 0 ? 1 : 0, 0)
            uniforms.p1 = SIMD4(
                props.number("grain", 0.35),
                props.number("grainSize", 1),
                props.number("dropout", 0.08),
                props.number("feather", 0.15)
            )
            uniforms.p2 = SIMD4(hasField ? 1 : 0, animated ? 1 : 0, fps, seed)
            uniforms.p3 = SIMD4(
                props.number("grainSmooth", 0),
                props.number("grainChroma", 0.4),
                props.number("mottle", 0),
                props.number("mottleScale", 8)
            )
            extended = [
                SIMD4(
                    props.number("spatter", 0),
                    props.number("spatterReach", 12),
                    props.number("spatterSize", 3),
                    props.number("spatterAngle", 0)
                ),
                SIMD4(props.number("spatterCone", 1), props.number("patches", 0), props.number("patchScale", 60), props.number("dissolve", 0)),
                SIMD4(props.number("tooth", 0), max(props.number("toothSize", 1), 0.1), props.number("toothAlpha", 0), props.number("toothClump", 0.3)),
            ]
            if let input {
                if hasField {
                    let fieldKey = "rtt:\(id):ink"
                    state.steps.append(.inkField(InkFieldCall(
                        sourceKey: input,
                        targetKey: fieldKey,
                        weight: weight,
                        roughness: roughness,
                        roughnessScale: max(props.number("roughnessScale", 4), 0.25),
                        softness: softness,
                        spread: spread,
                        grainEdge: grainEdge,
                        grainSize: max(props.number("grainSize", 1), 0.1),
                        animated: animated,
                        fps: fps,
                        seed: seed,
                        label: "TextTextureInk:\(id)"
                    )))
                    reads = [input, fieldKey]
                } else {
                    reads = [input, input]
                }
            }
        case .halation:
            // Native halation, built as an outer glow: soft core + exact-distance glow falloff, behind the core.
            uniforms.color = props.color("color", "#ff9a4d")
            uniforms.p0 = SIMD4(
                // Not `opacity`: that is every node's layer opacity (it would fade the text too).
                props.number("intensity", 0.55),
                props.string("placement", "behind") == "over" ? 1 : 0,
                props.number("echoCore", 0.35),
                props.number("echoGlow", 1)
            )
            uniforms.p1 = SIMD4(
                props.number("echoes", 0),
                props.number("echoSpacing", 12),
                props.number("echoAngle", 222),
                props.number("echoDecay", 0.7)
            )
            uniforms.p2.x = props.number("echoTint", 0.5)
            if let offset = props.object("glowOffset") {
                func num(_ k: String, _ d: Float) -> Float { if case .number(let v)? = offset[k] { return Float(v) }; return d }
                uniforms.p2.y = num("distance", 0)
                uniforms.p2.z = num("angle", 315)
            }
            // Streak (HaloExtra at buffer 1): a directional light trail.
            var streakBlock = [SIMD4<Float>](repeating: .zero, count: 3)
            if let streak = props.object("streak") {
                func num(_ k: String, _ d: Float) -> Float { if case .number(let v)? = streak[k] { return Float(v) }; return d }
                streakBlock[0] = SIMD4(num("amount", 1), num("length", 40), num("angle", 180), num("balance", 1))
                streakBlock[1] = SIMD4(num("spread", 2), num("ripple", 0), num("rippleSpacing", 14), num("tint", 0.3))
                let source: Float = { if case .string(let v)? = streak["source"], v == "edges" { return 1 }; return 0 }()
                let mode: Float = { if case .string(let v)? = streak["mode"], v == "extrude" { return 1 }; return 0 }()
                streakBlock[2] = SIMD4(num("taps", 32), source, num("edgeFocus", 2), mode)
            }
            extended = streakBlock
            if props.raw["nearColor"] != nil {
                let near = props.color("nearColor", "#ffcc66")
                uniforms.p3 = SIMD4(near.x, near.y, near.z, props.number("nearAmount", 1))
            }
            let contours = ["exponential": Float(0), "gaussian": 1, "linear": 2]
            if let input {
                let coreKey = "rtt:\(id):core"
                let glowKey = "rtt:\(id):glow"
                state.steps.append(.haloField(HaloFieldCall(
                    sourceKey: input,
                    coreKey: coreKey,
                    glowKey: glowKey,
                    softness: max(props.number("softness", 4), 0),
                    size: max(props.number("size", 50), 0.5),
                    spread: max(props.number("spread", 0), 0),
                    contour: contours[props.string("contour", "exponential")] ?? 0,
                    tail: props.number("tail", 0),
                    label: "HalationField:\(id)"
                )))
                reads = [input, coreKey, glowKey]
            }
        case .gradientMap:
            // Stops: [{position 0..1, color}] up to 8, sorted by position. Default black → white.
            var stops: [(Float, SIMD4<Float>)] = []
            if case .array(let list)? = props.raw["stops"] {
                for item in list.prefix(8) {
                    guard case .object(let o) = item else { continue }
                    let pos: Float = { if case .number(let v)? = o["position"] { return Float(v) }; return 0 }()
                    let hex: String = { if case .string(let v)? = o["color"] { return v }; return "#000000" }()
                    stops.append((pos, Props(raw: ["c": .string(hex)]).color("c", "#000000")))
                }
            }
            if stops.isEmpty { stops = [(0, Props(raw: [:]).color("c", "#000000")), (1, Props(raw: [:]).color("c", "#ffffff"))] }
            stops.sort { $0.0 < $1.0 }
            var block = [SIMD4<Float>](repeating: .zero, count: 9)
            for (i, s) in stops.enumerated() { block[i] = SIMD4(s.1.x, s.1.y, s.1.z, s.0) }
            let spaces = ["srgb": Float(0), "linear": 1, "oklab": 2]
            block[8] = SIMD4(Float(stops.count), spaces[props.string("space", "srgb")] ?? 0,
                             props.number("amount", 1), props.bool("reverse", false) ? 1 : 0)
            extended = block
            uniforms.p0.x = props.bool("transparent", false) ? 1 : 0
            uniforms.p0.y = props.number("alphaRamp", 0.15)
            uniforms.p1 = SIMD4(props.number("noise", 0), props.number("noiseSize", 1.5),
                                props.number("seed", 0), props.number("noiseClump", 0.35))
            uniforms.p2.x = props.number("noiseFloor", 0)
        case .smudge:
            var block = [SIMD4<Float>](repeating: .zero, count: 40)
            var count = 0
            if case .array(let list)? = props.raw["points"] {
                for item in list.prefix(8) {
                    guard case .object(let o) = item else { continue }
                    let p = Props(raw: o)
                    let c = p.color("stain", "#ff6a10")
                    block[4 * count] = SIMD4(p.number("x", 0.5), p.number("y", 0.5), p.number("reach", 0.08), p.number("blur", 20))
                    block[4 * count + 1] = SIMD4(p.number("dx", 0), p.number("dy", 0), p.number("stretch", 1), p.number("angle", 0))
                    block[4 * count + 2] = SIMD4(c.x, c.y, c.z, p.number("stainAmount", 0.7))
                    block[4 * count + 3] = SIMD4(p.number("keep", 0.4), p.number("spread", 0), p.number("core", 0.5), p.number("smear", 1))
                    let deep = p.color("stainDeep", p.string("stain", "#ff6a10"))
                    block[32 + count] = SIMD4(deep.x, deep.y, deep.z, p.number("trail", 0))
                    count += 1
                }
            }
            uniforms.p0.x = Float(count)
            extended = block
        case .distress:
            // Base values are the defaults for every point; `amount` is the wear everywhere (0 = only at points).
            uniforms.p0 = SIMD4(props.number("depth", 6), props.number("grain", 1.5), props.number("bias", 0), props.number("holes", 0))
            uniforms.p1 = SIMD4(props.number("throw", 0), props.number("angle", 0), props.number("clump", 0.3), props.number("amount", 0))
            uniforms.p2.y = props.number("seed", 0)
            var block = [SIMD4<Float>](repeating: .zero, count: 48)
            var count = 0
            if case .array(let list)? = props.raw["points"] {
                for item in list.prefix(16) {
                    guard case .object(let o) = item else { continue }
                    let p = Props(raw: o)
                    block[3 * count] = SIMD4(p.number("x", 0.5), p.number("y", 0.5), p.number("reach", 0.08), p.number("amount", 1))
                    block[3 * count + 1] = SIMD4(p.number("depth", uniforms.p0.x), p.number("grain", uniforms.p0.y),
                                                 p.number("bias", uniforms.p0.z), p.number("holes", uniforms.p0.w))
                    block[3 * count + 2] = SIMD4(p.number("throw", uniforms.p1.x), p.number("angle", uniforms.p1.y),
                                                 p.number("clump", uniforms.p1.z), 0)
                    count += 1
                }
            }
            uniforms.p2.x = Float(count)
            extended = block
        case .bleed:
            // Base values are the defaults for every point.
            let base = (radius: props.number("radius", 24), stretch: props.number("stretch", 1), angle: props.number("angle", 0),
                        level: props.number("level", 0.3), gain: props.number("gain", 6), core: props.number("core", 0.5))
            var block = [SIMD4<Float>](repeating: .zero, count: 64)
            var count = 0
            if case .array(let list)? = props.raw["points"] {
                for item in list.prefix(16) {
                    guard case .object(let o) = item else { continue }
                    let p = Props(raw: o)
                    block[4 * count] = SIMD4(p.number("x", 0.5), p.number("y", 0.5), p.number("reach", 0.08), p.number("amount", 1))
                    block[4 * count + 1] = SIMD4(p.number("radius", base.radius), p.number("stretch", base.stretch),
                                                 p.number("angle", base.angle), p.number("level", base.level))
                    block[4 * count + 2] = SIMD4(p.number("gain", base.gain), p.number("core", base.core), p.number("dx", 0), p.number("dy", 0))
                    block[4 * count + 3] = SIMD4(p.number("coreFade", 0), p.number("coreBlur", 1), 0, 0)
                    count += 1
                }
            }
            uniforms.p0.x = Float(count)
            extended = block
        case .blur:
            uniforms.p0 = SIMD4(props.number("sigma", 4), props.number("stretch", 1), props.number("angle", 0), 0)
            var block = [SIMD4<Float>](repeating: .zero, count: 32)
            var count = 0
            if case .array(let list)? = props.raw["points"] {
                for item in list.prefix(16) {
                    guard case .object(let o) = item else { continue }
                    let p = Props(raw: o)
                    block[2 * count] = SIMD4(p.number("x", 0.5), p.number("y", 0.5), p.number("reach", 0.08), p.number("sigma", uniforms.p0.x))
                    block[2 * count + 1] = SIMD4(p.number("stretch", 1), p.number("angle", 0), 0, 0)
                    count += 1
                }
            }
            uniforms.p0.w = Float(count)
            extended = block
        case .inkNoise:
            uniforms.p0 = SIMD4(props.number("amount", 0.15), props.number("size", 1.5), props.number("clump", 0.2), props.number("floor", 0.1))
            var block = [SIMD4<Float>](repeating: .zero, count: 32)
            var count = 0
            if case .array(let list)? = props.raw["points"] {
                for item in list.prefix(16) {
                    guard case .object(let o) = item else { continue }
                    let p = Props(raw: o)
                    block[2 * count] = SIMD4(p.number("x", 0.5), p.number("y", 0.5), p.number("reach", 0.08), p.number("amount", uniforms.p0.x))
                    block[2 * count + 1] = SIMD4(p.number("fade", 1), p.number("size", uniforms.p0.y), 0, 0)
                    count += 1
                }
            }
            uniforms.p1 = SIMD4(props.number("seed", 0), Float(count), 0, 0)
            extended = block
        case .smudgeStroke:
            var block = [SIMD4<Float>](repeating: .zero, count: 24)
            var count = 0
            if case .array(let list)? = props.raw["strokes"] {
                for item in list.prefix(8) {
                    guard case .object(let o) = item else { continue }
                    let p = Props(raw: o)
                    let from = p.vec2("from", SIMD2(0.5, 0.5)), to = p.vec2("to", SIMD2(0.4, 0.5))
                    block[3 * count] = SIMD4(from.x, from.y, to.x, to.y)
                    block[3 * count + 1] = SIMD4(p.number("radius", 40), p.number("carry", 60), p.number("strength", 1), p.number("soften", 2))
                    block[3 * count + 2] = SIMD4(p.number("hardness", 0.3), 0, 0, 0)
                    count += 1
                }
            }
            uniforms.p0.x = Float(count)
            extended = block
        case .focusPeak:
            uniforms.p0 = SIMD4(props.number("amount", 1), props.number("radius", 6), props.number("level", 0.3), props.number("gain", 3))
            uniforms.p1 = SIMD4(props.number("curve", 1), props.string("mode", "outer") == "both" ? 1 : 0, 0, 0)
            uniforms.p2 = SIMD4(props.number("dx", 0), props.number("dy", 0), 0, 0)
            var block = [SIMD4<Float>](repeating: .zero, count: 16)
            var count = 0
            if case .array(let list)? = props.raw["points"] {
                for item in list.prefix(8) {
                    guard case .object(let o) = item else { continue }
                    let p = Props(raw: o)
                    block[2 * count] = SIMD4(p.number("x", 0.5), p.number("y", 0.5), p.number("reach", 0.08), p.number("amount", 1))
                    block[2 * count + 1] = SIMD4(p.number("radius", uniforms.p0.y), 0, 0, 0)
                    count += 1
                }
            }
            uniforms.p1.z = Float(count)
            extended = block
        case .defocus:
            let from = props.vec2("from", SIMD2(0, 0.5)), to = props.vec2("to", SIMD2(1, 0.5))
            uniforms.p0 = SIMD4(props.number("radius", 20), props.number("toRadius", 0), from.x, from.y)
            uniforms.p1 = SIMD4(to.x, to.y, props.number("stretch", 1), props.number("angle", 0))
            uniforms.p2.x = props.number("curve", 1)
            var spots = [SIMD4<Float>](repeating: .zero, count: 4)
            var spotCount = 0
            if case .array(let list)? = props.raw["spots"] {
                for item in list.prefix(4) {
                    guard case .object(let o) = item else { continue }
                    func num(_ k: String, _ d: Float) -> Float { if case .number(let v)? = o[k] { return Float(v) }; return d }
                    spots[spotCount] = SIMD4(num("x", 0.5), num("y", 0.5), num("radius", 20), num("reach", 0.1))
                    spotCount += 1
                }
            }
            uniforms.p2.y = Float(spotCount)
            extended = spots
        case .warp:
            let styles = ["arc": Float(0), "arch": 1, "bulge": 2, "flag": 3, "wave": 4, "rise": 5,
                          "fish": 6, "fisheye": 7, "inflate": 8, "squeeze": 9, "twist": 10, "none": -1]
            uniforms.p0 = SIMD4(
                styles[props.string("style", "arc")] ?? 0,
                props.number("bend", 0.5),
                props.number("horizontal", 0),
                props.number("vertical", 0)
            )
            let center = props.vec2("center", SIMD2(0.5, 0.5))
            uniforms.p1 = SIMD4(center.x, center.y, props.number("width", 0.8), props.number("height", 0.3))
            uniforms.p2 = SIMD4(props.number("rotation", 0), props.number("skew", 0), props.number("stretch", 1), 0)
            extended = warpExtended(props)
        case .waveWarp:
            uniforms.p0 = SIMD4(
                props.number("amplitude", 20),
                props.number("wavelength", 200),
                props.number("direction", 0),
                props.number("phase", 0)
            )
            let shapes = ["sine": Float(0), "triangle": 1, "square": 2, "noise": 3]
            uniforms.p1 = SIMD4(
                shapes[props.string("shape", "sine")] ?? 0,
                props.number("speed", 0),
                props.number("turbulence", 0),
                props.string("edges", "clamp") == "transparent" ? 1 : 0
            )
        case .ripple:
            let center = props.vec2("center", SIMD2(0.5, 0.5))
            uniforms.p0 = SIMD4(center.x, center.y, props.number("wavelength", 80), props.number("amplitude", 6))
            let edges: [String: Float] = ["clamp": 0, "mirror": 1, "transparent": 2]
            uniforms.p1 = SIMD4(
                props.number("speed", 0.5),
                props.number("phase", 0),
                props.number("decay", 0.15),
                edges[props.string("edges", "clamp")] ?? 0
            )
            uniforms.p2 = SIMD4(min(max(props.number("crest", 0), 0), 1), min(max(props.number("chroma", 0), 0), 3),
                                 props.string("pattern", "rings") == "field" ? 1 : 0, max(props.number("inner", 0), 0))
            uniforms.p3 = SIMD4(max(props.number("gravity", 0), 0), max(props.number("gravityReach", 200), 1),
                                 max(props.number("gravityHold", 0), 0), 0)
            extended = rippleExtended(props)
        case .line:
            let a = props.vec2("pointA", SIMD2(0.2, 0.5))
            let b = props.vec2("pointB", SIMD2(0.8, 0.5))
            uniforms.color = props.color("color", "#ffffff")
            uniforms.p0 = SIMD4(a.x, a.y, props.number("thickness", 0.01), lineStyle(props.string("style", "solid")))
            uniforms.p1 = SIMD4(b.x, b.y, props.number("dashLength", 0.05), props.number("gapLength", 0.025))
            uniforms.p2 = SIMD4(lineCap(props.string("capStart", "rounded")), lineCap(props.string("capEnd", "rounded")), 0, 0)
        case .audioSpectrum:
            uniforms.color = props.color("color", "#ffffff")
            extended = audioSpectrumExtended(props, color: uniforms.color)
        case .soundForm:
            extended = soundFormExtended(props)
        case .analogSignal, .vhsTape, .crt, .dither:
            AnalogVideo.pack(drawKind, props: props, uniforms: &uniforms, extended: &extended)
        case .group, .stub, .inkFringe:
            break
        }

        return appendDraw(
            entry: entry,
            isRoot: isRoot,
            id: id,
            reads: reads,
            uniforms: uniforms,
            label: node.type,
            component: node.type,
            extended: extended,
            vectorKey: glassVectorKey,
            state: &state
        )
    }

    private static func emitGenerated(
        _ node: SceneNode,
        spec: GeneratedSpec,
        isRoot: Bool,
        id: String,
        props: Props,
        state: inout ComposeState
    ) -> String? {
        var reads: [String] = []
        if spec.readsChild {
            var childKeys: [String] = []
            for child in node.children ?? [] {
                if let key = emit(child, isRoot: false, state: &state) {
                    childKeys.append(key)
                }
            }
            guard let input = collapseChildren(childKeys, owner: id, kind: .saturation, state: &state) else {
                return appendDraw(
                    entry: "fragment_SolidColor",
                    isRoot: isRoot,
                    id: id,
                    reads: [],
                    uniforms: NodeUniforms(),
                    label: "\(node.type)-empty",
                    state: &state
                )
            }
            reads = [input]
        }

        var slots = [Float](repeating: 0, count: 12)
        for index in spec.floatKeys.indices where index < 12 {
            let fallback = index < spec.floatDefaults.count ? spec.floatDefaults[index] : 0
            slots[index] = props.number(spec.floatKeys[index], fallback)
        }
        var uniforms = NodeUniforms()
        uniforms.p0 = SIMD4(slots[0], slots[1], slots[2], slots[3])
        uniforms.p1 = SIMD4(slots[4], slots[5], slots[6], slots[7])
        if spec.hasVec {
            let point = props.vec2(spec.vecKey, SIMD2(spec.vecX, spec.vecY))
            uniforms.p2 = SIMD4(slots[8], slots[9], point.x, point.y)
        } else {
            uniforms.p2 = SIMD4(slots[8], slots[9], slots[10], slots[11])
        }
        if spec.hasColor {
            uniforms.color = props.color(spec.colorKey, spec.colorDefault)
        }
        if spec.hasColor2 {
            uniforms.p3 = props.color(spec.color2Key, spec.color2Default)
        }
        return appendDraw(
            entry: "fragment_\(node.type)",
            isRoot: isRoot,
            id: id,
            reads: reads,
            uniforms: uniforms,
            label: node.type,
            component: node.type,
            state: &state
        )
    }

    private static func appendDraw(
        entry: String,
        isRoot: Bool,
        id: String,
        reads: [String],
        uniforms: NodeUniforms,
        label: String,
        component: String = "",
        extended: [SIMD4<Float>] = [],
        vectorKey: String? = nil,
        state: inout ComposeState
    ) -> String? {
        let target = isRoot ? nil : "rtt:\(id)"
        state.steps.append(.draw(DrawCall(
            targetKey: target,
            entry: entry,
            reads: reads,
            uniforms: uniforms,
            label: label,
            component: component,
            nodeID: id,
            extended: extended,
            vectorKey: vectorKey
        )))
        return target
    }

    /// InkFringe: the last child is a text layer, the children before it are what lies under it. Each colour
    /// channel of the layer is blurred with its own sigma (green sharpest, blue widest, as a lens with
    /// chromatic aberration does) and laid over the backdrop per channel, so the letters get a coloured
    /// soft edge that depends on the backdrop. Sigmas are canvas px.
    private static func emitInkFringe(_ node: SceneNode, isRoot: Bool, id: String, props: Props, state: inout ComposeState) -> String? {
        var childKeys: [String] = []
        for child in node.children ?? [] {
            if let key = emit(child, isRoot: false, state: &state) { childKeys.append(key) }
        }
        guard childKeys.count >= 2, let layer = childKeys.last else {
            let target = isRoot ? nil : "rtt:\(id)"
            state.steps.append(.blend(BlendCall(targetKey: target, sources: childKeys, label: "InkFringe-empty:\(id)")))
            return target
        }
        let under = Array(childKeys.dropLast())
        var backdrop = under[0]
        if under.count > 1 {
            backdrop = "rtt:\(id):backdrop"
            state.steps.append(.blend(BlendCall(targetKey: backdrop, sources: under, label: "InkFringeBackdrop:\(id)")))
        }
        var uniforms = NodeUniforms()
        let sigmas = [props.number("sigmaR", 1.3), props.number("sigmaG", 0.8), props.number("sigmaB", 3)]
        var blurKeys: [String] = []
        for (index, sigma) in sigmas.enumerated() {
            let key = "rtt:\(id):blur\(index)"
            blurKeys.append(key)
            state.steps.append(.inkField(InkFieldCall(
                sourceKey: layer,
                targetKey: key,
                weight: 0,
                roughness: 0,
                roughnessScale: 1,
                softness: 0,
                spread: max(sigma, 0.05),
                animated: false,
                fps: 0,
                seed: 0,
                label: "InkFringeBlur\(index):\(id)"
            )))
        }
        uniforms.p0 = SIMD4(props.number("gainR", 1), props.number("gainG", 1), props.number("gainB", 1), props.number("amount", 1))
        return appendDraw(
            entry: "fragment_InkFringe", isRoot: isRoot, id: id, reads: [backdrop, layer] + blurKeys,
            uniforms: uniforms, label: "InkFringe", component: node.type, state: &state
        )
    }

    private static func collapseChildren(_ keys: [String], owner: String, kind: DrawKind, state: inout ComposeState) -> String? {
        if keys.isEmpty { return nil }
        if keys.count == 1 { return keys[0] }
        if kind == .group { return nil }
        let key = "rtt:\(owner):children"
        state.steps.append(.blend(BlendCall(targetKey: key, sources: keys, label: "children:\(owner)")))
        return key
    }

    private static func readsChildren(_ kind: DrawKind) -> Bool {
        switch kind {
        case .solid, .image, .text, .line, .audioSpectrum, .stub:
            return false
        default:
            return true
        }
    }

    private static func entryName(_ kind: DrawKind) -> String {
        switch kind {
        case .solid: return "fragment_SolidColor"
        case .image, .text: return "fragment_Image"
        case .chromatic: return "fragment_ChromaticAberration"
        case .dropShadow: return "fragment_DropShadow"
        case .lens: return "fragment_LensDistortion"
        case .glass: return "fragment_Glass"
        case .filmGrain: return "fragment_FilmGrain"
        case .paper: return "fragment_Paper"
        case .filmStock: return "fragment_FilmStock"
        case .saturation: return "fragment_Saturation"
        case .vibrance: return "fragment_Vibrance"
        case .watercolor: return "fragment_Watercolor"
        case .glow: return "fragment_Glow"
        case .bloom: return "fragment_Bloom"
        case .textTexture: return "fragment_TextTexture"
        case .halation: return "fragment_Halation"
        case .inkFringe: return "fragment_InkFringe"
        case .waveWarp: return "fragment_WaveWarp"
        case .ripple: return "fragment_Ripple"
        case .warp: return "fragment_Warp"
        case .gradientMap: return "fragment_GradientMap"
        case .defocus: return "fragment_Defocus"
        case .smudge: return "fragment_Smudge"
        case .distress: return "fragment_Distress"
        case .focusPeak: return "fragment_FocusPeak"
        case .bleed: return "fragment_Bleed"
        case .blur: return "fragment_Blur"
        case .inkNoise: return "fragment_InkNoise"
        case .smudgeStroke: return "fragment_SmudgeStroke"
        case .line: return "fragment_Line"
        case .audioSpectrum: return "fragment_AudioSpectrum"
        case .soundForm: return "fragment_SoundForm"
        case .analogSignal: return "fragment_AnalogSignal"
        case .vhsTape: return "fragment_VHSTape"
        case .crt: return "fragment_CRT"
        case .dither: return "fragment_Dither"
        case .stub: return "fragment_Stub"
        case .group: return "fragment_Blit"
        }
    }

    /// Number of float4 in `AudioSpectrumExtra` (Shaders.metal): 4 header vectors, 16 band vectors (64 bands) and
    /// 3 tip vectors.
    static let audioSpectrumVectors = 23

    /// `AudioSpectrumExtra` (Shaders.metal) with every band 0. `withAudio` writes the bands each frame.
    private static func audioSpectrumExtended(_ props: Props, color: SIMD4<Float>) -> [SIMD4<Float>] {
        var block = [SIMD4<Float>](repeating: .zero, count: audioSpectrumVectors)
        let bands = Float(min(max(Int(props.number("bandCount", 48).rounded()), 8), 64))
        let center = props.vec2("center", SIMD2(0.5, 0.5))
        block[0] = SIMD4(props.string("style", "bars") == "wave" ? 1 : 0, bands,
                         min(max(props.number("barWidth", 0.55), 0), 1), min(max(props.number("roundness", 0.5), 0), 1))
        block[1] = SIMD4(props.bool("mirror", false) ? 1 : 0, props.number("gain", 1), max(props.number("floor", 0.02), 0),
                         min(max(props.number("glow", 0), 0), 1))
        block[2] = color
        block[3] = SIMD4(center.x, center.y, props.number("width", 0.8), props.number("height", 0.3))
        if let tips = props.object("tips"), let (c1, c2) = twoColors(tips) {
            block[20] = c1
            block[21] = c2
            block[22] = SIMD4(1, min(max(tipNumber(tips, "threshold", 0.45), 0), 1), min(max(tipNumber(tips, "length", 0.35), 0.01), 1),
                             tips["only"] == .bool(true) ? 1 : 0)
        }
        return block
    }

    /// The first two colours of an object's `colors` list, linear (a single colour fills both). Nil without one.
    private static func twoColors(_ object: [String: JSONValue]) -> (SIMD4<Float>, SIMD4<Float>)? {
        guard case .array(let list)? = object["colors"] else { return nil }
        let colors = list.compactMap { value -> SIMD4<Float>? in
            guard case .string(let hex) = value else { return nil }
            return Props(raw: ["c": .string(hex)]).color("c", hex)
        }
        guard let first = colors.first else { return nil }
        return (first, colors.count > 1 ? colors[1] : first)
    }

    private static func tipNumber(_ object: [String: JSONValue], _ key: String, _ fallback: Float) -> Float {
        if case .number(let v)? = object[key] { return Float(v) }
        return fallback
    }

    /// Number of float4 in `SoundFormExtra` (Shaders.metal): 7 header vectors, 8 palette colours and 16 band vectors.
    static let soundFormVectors = 31
    /// First palette vector of `SoundFormExtra`.
    static let soundFormPalette = 7
    /// First band vector of `SoundFormExtra`.
    static let soundFormBands = 15
    /// Seconds of analysis that `withAudio` averages into each `SoundForm` band, so the outline moves like a liquid,
    /// not at the frame rate of the analysis.
    static let soundFormSmoothing = 0.12

    /// `SoundFormExtra` (Shaders.metal) with every band 0. `withAudio` writes the bands and the mean level each frame.
    /// e[0] = (centre x, centre y, width, height) in canvas fractions; e[1] = (roundness exponent, bulge, refraction px,
    /// rim px); e[2] = (cycle s, seed, colour count, flow); e[3] = (glow, fill, band count, amount); e[4] = (reach,
    /// chroma, mean level, mirror); e[5] = (shape 0 form | 1 lobes | 2 blobs, lobe count, spin, centre line); e[6] = edge
    /// colour of the lobes; e[7...14] = palette; e[15...30] = band levels.
    private static func soundFormExtended(_ props: Props) -> [SIMD4<Float>] {
        var block = [SIMD4<Float>](repeating: .zero, count: soundFormVectors)
        let center = props.vec2("center", SIMD2(0.5, 0.5))
        block[0] = SIMD4(center.x, center.y, max(props.number("width", 0.4), 0.01), max(props.number("height", 0.2), 0.01))
        block[1] = SIMD4(min(max(props.number("roundness", 4), 2), 12), max(props.number("bulge", 0.6), 0),
                         props.number("refraction", 24), max(props.number("rim", 10), 0.5))
        var colors: [SIMD4<Float>] = []
        if case .array(let list)? = props.raw["palette"] {
            for value in list.prefix(8) {
                if case .string(let hex) = value { colors.append(Props(raw: ["c": .string(hex)]).color("c", "#ffffff")) }
            }
        }
        if colors.isEmpty {
            colors = ["#ff5a36", "#ffb453", "#fff6e8", "#7f8fa3"].map { Props(raw: ["c": .string($0)]).color("c", $0) }
        }
        for (i, color) in colors.enumerated() { block[soundFormPalette + i] = color }
        block[2] = SIMD4(max(props.number("cycle", 4), 0.1), props.number("seed", 0), Float(colors.count),
                         props.number("flow", 0.15))
        let bands = Float(min(max(Int(props.number("bandCount", 32).rounded()), 2), 64))
        block[3] = SIMD4(max(props.number("glow", 0.4), 0), min(max(props.number("fill", 0.85), 0), 1), bands,
                         min(max(props.number("amount", 1), 0), 1))
        block[4] = SIMD4(max(props.number("reach", 1), 0), max(props.number("chroma", 0.5), 0), 0,
                         props.bool("mirror", false) ? 1 : 0)
        block[5] = SIMD4(Self.soundFormShape(props.string("shape", "form")),
                         Float(min(max(Int(props.number("lobes", 7).rounded()), 1), 15)),
                         props.number("spin", 0.6), max(props.number("line", 1), 0))
        block[6] = props.color("edgeColor", "#6f8fd6")
        return block
    }

    /// A copy of `ir` whose `AudioSpectrum` and `SoundForm` draws carry the bands of the audio at `time`, resampled to each
    /// node's band count by `spectrumBars`. No analysis leaves the bands 0. Bands enter the frame here, never through
    /// a recompose (I-AUD-1). A draw whose bands did not change equals last frame's, so the step cache reuses it.
    static func withAudio(_ ir: CompositionIR, analysis: AudioAnalysis?, time: Double) -> CompositionIR {
        guard let analysis else { return ir }
        var result = withSoundFormAudio(withRippleAudio(ir, analysis: analysis, time: time), analysis: analysis, time: time)
        let source = analysis.frame(at: time).bands
        let indices = result.steps.indices.filter {
            if case .draw(let call) = result.steps[$0] { return call.component == "AudioSpectrum" && call.extended.count == audioSpectrumVectors }
            return false
        }
        guard !indices.isEmpty else { return result }
        for index in indices {
            guard case .draw(var call) = result.steps[index] else { continue }
            let count = min(max(Int(call.extended[0].y), 1), 64)
            for slot in 0..<16 { call.extended[4 + slot] = .zero }
            let bars = spectrumBars(source, count: count)
            for band in 0..<bars.count { call.extended[4 + band / 4][band % 4] = bars[band] }
            result.steps[index] = .draw(call)
        }
        return result
    }

    /// A copy of `ir` whose `SoundForm` draws carry the smoothed bands (`soundFormSource`, resampled to each node's band
    /// count) and their mean level (e[4].z) (I-AUD-1).
    static func withSoundFormAudio(_ ir: CompositionIR, analysis: AudioAnalysis, time: Double) -> CompositionIR {
        var result = ir
        var smoothed: [Float]?
        for index in result.steps.indices {
            guard case .draw(var call) = result.steps[index], call.component == "SoundForm",
                  call.extended.count == soundFormVectors else { continue }
            let source = smoothed ?? soundFormSource(analysis, time: time)
            smoothed = source
            let bars = spectrumBars(source, count: min(max(Int(call.extended[3].z), 2), 64))
            for slot in 0..<16 { call.extended[soundFormBands + slot] = .zero }
            for band in 0..<bars.count { call.extended[soundFormBands + band / 4][band % 4] = bars[band] }
            call.extended[4].z = bars.isEmpty ? 0 : bars.reduce(0, +) / Float(bars.count)
            result.steps[index] = .draw(call)
        }
        return result
    }

    /// The analysis bands averaged over the `soundFormSmoothing` seconds before `time` (5 frames, newer ones weigh more).
    /// The shape code of a SoundForm `shape` name: 0 form, 1 lobes, 2 blobs.
    static func soundFormShape(_ name: String) -> Float {
        switch name {
        case "lobes": return 1
        case "blobs": return 2
        default: return 0
        }
    }

    /// The result depends only on (analysis, time).
    static func soundFormSource(_ analysis: AudioAnalysis, time: Double) -> [Float] {
        let weights: [Float] = [5, 4, 3, 2, 1]
        var sum: [Float] = []
        for (k, weight) in weights.enumerated() {
            let bands = analysis.frame(at: max(time - soundFormSmoothing * Double(k) / 4, 0)).bands
            if sum.isEmpty { sum = [Float](repeating: 0, count: bands.count) }
            for i in 0..<min(bands.count, sum.count) { sum[i] += bands[i] * weight }
        }
        let total = weights.reduce(0, +)
        return sum.map { $0 / total }
    }

    /// The analysis bands resampled to `count` bars. Each bar is a triangle-weighted mean of the source bands within one
    /// bar width (at least one source band) of its centre, so neighbouring bars overlap and each bar reads at least two
    /// source bands when there are more bands than bars: a single silent source band (a notch in the recording's
    /// spectrum) does not leave a bar that never moves. Equal counts map one to one. Empty for an empty source.
    static func spectrumBars(_ source: [Float], count: Int) -> [Float] {
        guard !source.isEmpty, count > 0 else { return [] }
        let step = Double(source.count) / Double(count)
        let radius = max(step, 1)
        return (0..<count).map { bar in
            let center = (Double(bar) + 0.5) * step
            let first = max(Int((center - radius).rounded(.down)), 0)
            let last = min(Int((center + radius).rounded(.up)), source.count - 1)
            var sum = 0.0, weight = 0.0
            for i in first...last {
                let w = max(1 - abs(Double(i) + 0.5 - center) / radius, 0)
                sum += w * Double(source[i])
                weight += w
            }
            return weight > 0 ? Float(sum / weight) : 0
        }
    }

    /// Number of float4 in `RippleExtra` (Shaders.metal): 1 header vector, 240 vectors of level history, 1 source vector
    /// and 3 glow vectors.
    static let rippleVectors = 245
    /// Index of the source vector in `RippleExtra`.
    static let rippleSource = 241
    /// Samples of the single-band history of a point source (vectors 1...16).
    static let rippleHistory = 64
    /// Samples of each band's history of a bars source; band b, sample k is float `b * rippleBarHistory + k` from vector 1.
    static let rippleBarHistory = 24
    /// Most bands a bars source carries (`rippleBarBands * rippleBarHistory` floats fill the 240 history vectors).
    static let rippleBarBands = 40

    /// `RippleExtra` (Shaders.metal) with every history sample 0. Header: (audio on, gain px, trail s, band index:
    /// 0 level, 1 low, 2 mid, 3 high). Source (last vector): (0 point | 1 bars, bands, width uv, 0). `withAudio` writes
    /// the history each frame.
    private static func rippleExtended(_ props: Props) -> [SIMD4<Float>] {
        var block = [SIMD4<Float>](repeating: .zero, count: rippleVectors)
        if let source = props.object("source"), case .string("bars")? = source["shape"] {
            func num(_ k: String, _ d: Float) -> Float { if case .number(let v)? = source[k] { return Float(v) }; return d }
            block[rippleSource] = SIMD4(1, min(max(num("bands", 40).rounded(), 1), Float(rippleBarBands)), max(num("width", 0.8), 0), 0)
        }
        if let glow = props.object("glow"), let (c1, c2) = twoColors(glow) {
            block[242] = c1
            block[243] = c2
            block[244] = SIMD4(max(tipNumber(glow, "amount", 0.3), 0), min(max(tipNumber(glow, "threshold", 0.45), 0), 1),
                               max(tipNumber(glow, "gain", 1), 0), 0)
        }
        guard let audio = props.object("audio") else { return block }
        func num(_ k: String, _ d: Float) -> Float { if case .number(let v)? = audio[k] { return Float(v) }; return d }
        var band: Float = 1
        if case .string(let name)? = audio["band"] {
            band = ["level": Float(0), "low": 1, "mid": 2, "high": 3][name] ?? 1
        }
        block[0] = SIMD4(1, num("gain", 20), max(num("trail", 4), 0.1), band)
        return block
    }

    /// A copy of `ir` whose `Ripple` draws with an `audio` prop carry the level history at `time` (I-AUD-1).
    private static func withRippleAudio(_ ir: CompositionIR, analysis: AudioAnalysis, time: Double) -> CompositionIR {
        var result = ir
        for index in ir.steps.indices {
            guard case .draw(var call) = ir.steps[index], call.component == "Ripple",
                  call.extended.count == rippleVectors, call.extended[0].x > 0.5 else { continue }
            if call.extended[rippleSource].x > 0.5 {
                fillRippleBarHistory(&call.extended, analysis: analysis, time: time)
            } else {
                fillRippleHistory(&call.extended, analysis: analysis, time: time)
            }
            result.steps[index] = .draw(call)
        }
        return result
    }

    /// Writes the band level history of a Ripple: sample k is the peak level in the window of width `trail / 63` around
    /// `time - k * trail / 63`, so a ring that left the centre k samples ago carries the loudness of that moment. The peak
    /// (not one read) keeps a short beat in the history from one frame to the next, while the sample grid moves with `time`.
    private static func fillRippleHistory(_ block: inout [SIMD4<Float>], analysis: AudioAnalysis, time: Double) {
        let bands: [TimelineAudioDrive.Band] = [.level, .low, .mid, .high]
        let band = bands[min(max(Int(block[0].w), 0), 3)]
        let step = Double(block[0].z) / Double(rippleHistory - 1)
        for k in 0..<rippleHistory {
            let center = time - Double(k) * step
            block[1 + k / 4][k % 4] = peakLevel(analysis, band: band, from: center - step / 2, to: center + step / 2)
        }
    }

    /// Writes the history of each spectrum band of a bars-source Ripple: band b, sample k is the peak of that band (the
    /// analysis bands resampled by `spectrumBars`, as `AudioSpectrum` draws them) in the window of width
    /// `trail / 23` around `time - k * trail / 23`. A wave that left bar b k samples ago carries that bar's height then.
    private static func fillRippleBarHistory(_ block: inout [SIMD4<Float>], analysis: AudioAnalysis, time: Double) {
        let count = Int(block[rippleSource].y)
        let step = Double(block[0].z) / Double(rippleBarHistory - 1)
        var peaks = [Float](repeating: 0, count: count)
        for k in 0..<rippleBarHistory {
            let center = time - Double(k) * step
            for b in 0..<count { peaks[b] = 0 }
            var frameTimes = [center - step / 2, center + step / 2]
            let first = Int((max(center - step / 2, 0) * analysis.frameRate).rounded(.up))
            let last = Int((max(center + step / 2, 0) * analysis.frameRate).rounded(.down))
            if first <= last { frameTimes += (first...last).map { Double($0) / analysis.frameRate } }
            for frameTime in frameTimes {
                let bars = spectrumBars(analysis.frame(at: frameTime).bands, count: count)
                for b in 0..<bars.count { peaks[b] = max(peaks[b], bars[b]) }
            }
            for b in 0..<count {
                let i = b * rippleBarHistory + k
                block[1 + i / 4][i % 4] = peaks[b]
            }
        }
    }

    /// The highest level of `band` from `start` to `end`: the two ends and every analysis frame between them.
    private static func peakLevel(_ analysis: AudioAnalysis, band: TimelineAudioDrive.Band, from start: Double, to end: Double) -> Float {
        var peak = max(analysis.frame(at: start).value(band), analysis.frame(at: end).value(band))
        let first = Int((max(start, 0) * analysis.frameRate).rounded(.up))
        let last = Int((max(end, 0) * analysis.frameRate).rounded(.down))
        if first <= last {
            for index in first...last {
                peak = max(peak, analysis.frame(at: Double(index) / analysis.frameRate).value(band))
            }
        }
        return Float(peak)
    }

    /// `WarpExtra` (25 float4, Shaders.metal): envelope edges and shifts, liquify bulges and pulls, flow, crisp.
    private static func warpExtended(_ props: Props) -> [SIMD4<Float>] {
        var e = [SIMD4<Float>](repeating: .zero, count: 25)
        func numbers(_ key: String) -> [Float] {
            guard case .array(let values)? = props.raw[key] else { return [] }
            return values.prefix(8).compactMap { if case .number(let v) = $0 { return Float(v) } else { return nil } }
        }
        let top = numbers("top"), bottom = numbers("bottom")
        for (i, v) in top.enumerated() { e[i / 4][i % 4] = v }
        for (i, v) in bottom.enumerated() { e[2 + i / 4][i % 4] = v }
        var bulgeCount = 0
        if case .array(let list)? = props.raw["bulges"] {
            for item in list.prefix(4) {
                guard case .object(let o) = item else { continue }
                func num(_ k: String, _ d: Float) -> Float { if case .number(let v)? = o[k] { return Float(v) }; return d }
                e[5 + bulgeCount] = SIMD4(num("x", 0.5), num("y", 0.5), num("radius", 0.15), num("strength", 0.4))
                bulgeCount += 1
            }
        }
        e[4] = SIMD4(Float(top.count), Float(bottom.count), Float(bulgeCount), props.number("crisp", 1))
        let topShift = numbers("topShift"), bottomShift = numbers("bottomShift")
        for (i, v) in topShift.enumerated() { e[12 + i / 4][i % 4] = v }
        for (i, v) in bottomShift.enumerated() { e[14 + i / 4][i % 4] = v }
        var pullCount = 0
        if case .array(let list)? = props.raw["pulls"] {
            for item in list.prefix(4) {
                guard case .object(let o) = item else { continue }
                func num(_ k: String, _ d: Float) -> Float { if case .number(let v)? = o[k] { return Float(v) }; return d }
                e[17 + 2 * pullCount] = SIMD4(num("x", 0.5), num("y", 0.5), num("radius", 0.15), num("twirl", 0))
                e[18 + 2 * pullCount] = SIMD4(num("dx", 0), num("dy", 0), 0, 0)
                pullCount += 1
            }
        }
        e[16] = SIMD4(Float(topShift.count), Float(bottomShift.count), Float(pullCount), 0)
        if let flow = props.object("flow") {
            func num(_ k: String, _ d: Float) -> Float { if case .number(let v)? = flow[k] { return Float(v) }; return d }
            e[9] = SIMD4(num("amount", 0), max(num("scale", 120), 1), num("stretch", 1), num("angle", 0))
            e[10] = SIMD4(num("octaves", 2), num("speed", 0), num("seed", 0), num("evolve", 0))
            e[11] = SIMD4(num("x", 1), num("y", 1), 0, 0)
        }
        return e
    }

    private static func lensUniforms(_ props: Props) -> NodeUniforms {
        var uniforms = NodeUniforms()
        let center = props.vec2("center", SIMD2(0.5, 0.5))
        uniforms.p0 = SIMD4(center.x, center.y, props.number("spread", 0.6), props.number("bias", 1))
        uniforms.p1 = SIMD4(props.number("angle", 0), props.number("perspective", 0.1), props.number("count", 35), props.number("dispersion", 1))
        uniforms.p2 = SIMD4(props.number("dispersionShift", 0), props.number("dispersionColor", 0.6), props.number("focusCenter", 0.8), props.number("focusEdges", 1))
        uniforms.p3 = SIMD4(props.number("swirl", 0.35), props.number("noise", 0), props.number("noiseFrequency", 0.25), props.number("noiseOffset", 0))
        uniforms.color = SIMD4(props.number("lensBulge", 0), props.number("lensCircle", 0), props.number("grainMixer", 0), props.number("grainOverlay", 0))
        return uniforms
    }

    /// Glass/index.ts defaults. thickness transform is `v * 0.5` (default 0.2 → 0.1).
    private static func glassUniforms(_ props: Props, shape: GlassShape) -> NodeUniforms {
        var uniforms = NodeUniforms()
        let center = props.vec2("center", SIMD2(0.5, 0.5))
        uniforms.p0 = SIMD4(center.x, center.y, props.number("scale", 1), props.number("rotation", 0))
        uniforms.p1 = SIMD4(
            props.number("refraction", 1),
            props.number("edgeSoftness", 0.1),
            props.number("thickness", 0.2) * 0.5,
            props.number("aberration", 0.5)
        )
        uniforms.p2 = SIMD4(props.number("innerZoom", 1), shape.radius, props.number("fresnel", 0.1), props.number("highlight", 0.05))
        uniforms.p3 = SIMD4(shape.kind, props.bool("cutout", false) ? 1 : 0, props.number("tintIntensity", 0), props.number("lightAngle", 300))
        uniforms.color = props.color("tintColor", "#ffffff")
        return uniforms
    }

    /// `GlassExtra` at `[[buffer(1)]]`.
    private static func glassExtended(_ props: Props, shape: GlassShape, hasFrost: Bool) -> [SIMD4<Float>] {
        [
            props.color("highlightColor", "#ffffff"),
            fresnelColorAndDarken(props),
            SIMD4(
                props.number("blur", 0),
                props.number("highlightSoftness", 0.5),
                props.number("fresnelSoftness", 0.1),
                props.bool("tintPreserveLuminosity", true) ? 1 : 0
            ),
            SIMD4(shape.height, shape.rounding, shape.rotation, hasFrost ? 1 : 0)
        ]
        + marchVectors(shape)
    }

    /// `fresnelColor` rgb, and in w the `darken` prop (0 to 1): the share of the tinted glass colour that is
    /// removed, so a shape is always darker than the backdrop under it.
    private static func fresnelColorAndDarken(_ props: Props) -> SIMD4<Float> {
        var color = props.color("fresnelColor", "#ffffff")
        color.w = min(max(props.number("darken", 0), 0), 1)
        return color
    }

    /// `march`, `rot0`, `rot1` on `GlassExtra`. Mode 0 is the analytic field.
    private static func marchVectors(_ shape: GlassShape) -> [SIMD4<Float>] {
        let halfDepth = max(0.001, shape.depth * 0.5)
        let bevel = min(max(shape.bevel, 0), halfDepth)
        let rBound = sqrt(0.5 * 0.5 + 0.5 * 0.5 + halfDepth * halfDepth) + bevel + 0.03
        let deg = Float.pi / 180
        let rx = shape.rotX * deg
        let ry = shape.rotY * deg
        let rz = shape.rotZ * deg
        // Field span as the web computes it (createSvg3dSdfSetup): the rotated bounding box of the
        // viewBox square and the slab, padded by bevel + 0.08. The web trims the box to the artwork's
        // ink; the full square here is the safe upper bound.
        func axis(_ v: SIMD3<Float>) -> Float {
            abs(v.x) * 0.5 + abs(v.y) * 0.5 + abs(v.z) * halfDepth + bevel + 0.08
        }
        let (cx, sx, cy, sy, cz, sz) = (cos(rx), sin(rx), cos(ry), sin(ry), cos(rz), sin(rz))
        // rotateZXY of the local x and y axes (same order as glassRotateZXY).
        let ex = SIMD3<Float>(cy * cz - sy * sx * sz, cy * sz + sy * sx * cz, -sy * cx)
        let ey = SIMD3<Float>(-cx * sz, cx * cz, sx)
        let spanMax = 2 * max(axis(ex), axis(ey))
        return [
            SIMD4(shape.sdfMode, halfDepth, bevel, rBound),
            SIMD4(cx, sx, cy, sy),
            SIMD4(cz, sz, spanMax, max(shape.perspective, 0))
        ]
    }

    /// Registers the media job of a Glass shape and names what the draw reads for it. An `.svg` source is measured live from
    /// its outline (I-VEC-LIVE): a `vector` job, an outline key, and no texture slot. Any other source is a sampled field at
    /// texture slot 2 (an empty source reads the shared empty field).
    private static func glassShapeMedia(_ shape: GlassShape, id: String, state: inout ComposeState) -> (fieldReads: [String], vectorKey: String?) {
        guard !shape.isVector else {
            state.media.append(.vector(key: "vec:\(id)", url: shape.sourceURL))
            return ([], "vec:\(id)")
        }
        let key = shape.sourceURL.isEmpty ? "media:sdf-empty" : "sdf:\(id)"
        state.media.append(.sdf(key: key, url: shape.sourceURL))
        return ([key], nil)
    }

    /// resolveShapeType (utilities/shapeEffectBounds.ts): `shapeType` prop, else the shape JSON
    /// `type`, else circleSDF. Glass default shape is `{"type":"sphere3D","radius":0.35}`.
    private static func glassShape(_ props: Props, state: inout ComposeState) -> GlassShape {
        let object = props.object("shape") ?? decodedShape(props.string("shape", #"{"type":"sphere3D","radius":0.35}"#))
        // The shape source: `shapeSdfUrl`, else the `svgUrl` inside `shape` (web v5 `isSvgShape`/`svgShapeBoundsUrl`).
        let url = firstNonEmpty(props.string("shapeSdfUrl", ""), stringField(object?["svgUrl"]))
        var type = props.string("shapeType", "")
        if type.isEmpty {
            type = stringField(object?["type"])
        }
        if type.isEmpty {
            type = "circleSDF"
        }
        var shape = GlassShape(type: type)
        if let value = numberField(object?["radius"]) {
            shape.radius = value
        }
        if let value = numberField(object?["height"]) {
            shape.height = value
        }
        if let value = numberField(object?["rounding"]) {
            shape.rounding = value
        }
        if let value = numberField(object?["rotation"]) {
            shape.rotation = value
        }
        if let value = numberField(object?["depth"]) {
            shape.depth = value
        }
        if let value = numberField(object?["bevel"]) {
            shape.bevel = value
        }
        if let value = numberField(object?["perspective"]) {
            shape.perspective = value
        }
        if let value = numberField(object?["rotX"]) {
            shape.rotX = value
        }
        if let value = numberField(object?["rotY"]) {
            shape.rotY = value
        }
        if let value = numberField(object?["rotZ"]) {
            shape.rotZ = value
        }
        shape.sourceURL = url
        if !url.isEmpty {
            // svgExtrude3D raymarches the uploaded field. Any other url is the flat SVG field.
            if type == "svgExtrude3D" || type.lowercased().hasSuffix("3d") {
                shape.sdfMode = 2
            } else {
                shape.sdfMode = 1
            }
        } else if glassVolumetricTypes.contains(type) || type.lowercased().hasSuffix("3d") {
            // The volumetric field compute (kit/sdf3d) is not ported. The flat circle stands in.
            state.sdfGaps.append("missing-sdf:\(type)")
        } else if type == "roundedRectSDF" {
            shape.kind = 1
        } else if type != "circleSDF" && type != "svg" {
            state.sdfGaps.append("unported-analytic-sdf:\(type)")
        }
        return shape
    }

    /// SHAPE3D_TYPES and SVG3D_TYPES in gpu/kit/sdf3d.ts.
    private static let glassVolumetricTypes: Set<String> = [
        "sphere3D", "cube3D", "torus3D", "octahedron3D", "cylinder3D", "capsule3D",
        "cone3D", "pyramid3D", "prism3D", "ellipsoid3D", "diamond3D", "link3D",
        "gem3D", "helix3D", "metaballs3D", "dodecahedron3D", "hemisphere3D",
        "ribbon3D", "blob3D", "gyroscope3D", "svgExtrude3D"
    ]

    private static func objectFit(_ name: String) -> Float {
        switch name {
        case "contain": return 1
        case "cover": return 2
        default: return 0
        }
    }

    private static func lineStyle(_ name: String) -> Float {
        switch name {
        case "dashed": return 1
        case "dotted": return 2
        default: return 0
        }
    }

    private static func lineCap(_ name: String) -> Float {
        name == "square" ? 0 : 1
    }

    private static func stockID(_ name: String) -> Float {
        switch name.lowercased() {
        case "portrait400": return 0
        case "vivid100": return 1
        case "chrome64": return 2
        case "slide100": return 3
        case "velvet50": return 4
        case "everyday400": return 5
        case "pastel400": return 6
        case "warm200": return 7
        case "instant": return 8
        case "mono400", "bw", "blackandwhite", "mono": return 9
        case "fuji", "velvia": return 2
        case "kodak", "gold": return 1
        default: return 0
        }
    }
}

/// Analytic sub-props (ANALYTIC_SDF_EXTRA_FIELDS initials: radius 0.35, height 0.25, rounding 0).
private struct GlassShape {
    var type: String
    var kind: Float = 0
    var radius: Float = 0.35
    var height: Float = 0.25
    var rounding: Float = 0
    var rotation: Float = 0
    var depth: Float = 0.5
    var bevel: Float = 0.02
    /// Camera distance in shape units for the marched 3D shapes. 0 is the web's orthographic view.
    var perspective: Float = GlassShape.defaultPerspective
    static let defaultPerspective: Float = 3
    var rotX: Float = 0
    var rotY: Float = 0
    var rotZ: Float = 0
    /// 0 analytic, 1 flat SVG field, 2 extruded SVG field.
    var sdfMode: Float = 0
    /// The SVG or `.bin` file the shape is measured from (empty for an analytic shape).
    var sourceURL = ""
    /// True for an `.svg` source: Glass reads its outline live (I-VEC-LIVE). A `.bin` source is a sampled field.
    var isVector: Bool { sourceURL.lowercased().hasSuffix(".svg") }
}

private struct ComposeState {
    var steps: [IRStep] = []
    var media: [MediaJob] = []
    var unknown: [String] = []
    var sdfGaps: [String] = []
    var nextID = 0
    var fonts: [String: String] = [:]
    /// How many Paper nodes enclose the node being emitted. A FilmGrain under Paper is resampled by the paper
    /// displacement, which smooths it by a size-dependent amount (see `fragment_FilmGrain`).
    var underPaper = 0
}

private func decodedShape(_ json: String) -> [String: JSONValue]? {
    guard let data = json.data(using: .utf8),
          let value = try? JSONDecoder().decode(JSONValue.self, from: data),
          case .object(let object) = value else {
        return nil
    }
    return object
}

private func firstNonEmpty(_ first: String, _ second: String) -> String {
    first.isEmpty ? second : first
}

private func stringField(_ value: JSONValue?) -> String {
    if case .string(let text) = value {
        return text
    }
    return ""
}

private func numberField(_ value: JSONValue?) -> Float? {
    if case .number(let number) = value {
        return Float(number)
    }
    return nil
}
