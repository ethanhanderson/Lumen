import CoreGraphics
import Foundation
import Metal
import QuartzCore
import simd

/// One cached frame to draw.
///
/// Not `Sendable`: `MTLTexture` is not in the macOS 27.3 SDK, and the engine adds no escape hatch for it (I-REN-6).
/// Build the quads on the thread that calls `draw` (the render thread): a quad holds a texture, and a texture is not handed
/// between threads (see `FrameResult` in the app for the one hand-over).
public struct CompositeQuad {
    /// The cached picture. nil draws `placeholder` (a frame that is not rendered yet); a texture, even a transparent one, never
    /// draws `placeholder`. The texture holds premultiplied alpha.
    public var texture: (any MTLTexture)?
    /// Where the frame goes on the target, in target pixels, origin top-left. It may lie partly or fully outside.
    public var rect: CGRect
    /// 0...1.
    public var opacity: Float
    /// Linear Display P3 colour of a frame with no texture (nil `texture` only).
    public var placeholder: SIMD4<Float>
    /// Width in target pixels of an outline drawn outside `rect` (selection); 0 for none.
    public var outlineWidth: Float
    public var outlineColor: SIMD4<Float>

    public init(
        texture: (any MTLTexture)?,
        rect: CGRect,
        opacity: Float = 1,
        placeholder: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 1),
        outlineWidth: Float = 0,
        outlineColor: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
    ) {
        self.texture = texture
        self.rect = rect
        self.opacity = opacity
        self.placeholder = placeholder
        self.outlineWidth = outlineWidth
        self.outlineColor = outlineColor
    }
}

/// The per-quad block of `vertexCompositeQuad` and `fragmentCompositeQuad` (`CompositeQuadUniforms` in `Shaders.metal`).
/// Five `float4`, so the Swift and Metal layouts agree without padding rules (`ShaderInterfaceTests` checks them).
struct CompositeQuadUniforms {
    /// x0, y0, x1, y1 of the geometry in target pixels: the rect grown by the outline.
    var outer: SIMD4<Float>
    /// x0, y0, x1, y1 of the picture rect.
    var inner: SIMD4<Float>
    var color: SIMD4<Float>
    var outlineColor: SIMD4<Float>
    /// x, y: target size; z: opacity; w: mode.
    var params: SIMD4<Float>

    enum Mode: Float {
        case sampled = 0
        case exactCopy = 1
        case placeholder = 2
    }
}

/// Draws many cached frame textures onto one target with a pan and zoom already applied by the host.
/// Shader entry points: `vertexCompositeQuad` and `fragmentCompositeQuad` (I-SHADER-1 checks them). Runs on the render thread (I-REN-6).
public final class CanvasCompositor {
    private let context: MetalContext
    private let sampler: MTLSamplerState
    /// Bound for a quad with no texture, which the shader never reads.
    private let unusedTexture: MTLTexture
    /// The pipelines of the two target formats, built in `init` so the first `draw` does not compile.
    private let pipelineSRGB: MTLRenderPipelineState
    private let pipelineHalf: MTLRenderPipelineState
    private static let maxFramesInFlight = 3
    private let framesInFlight = DispatchSemaphore(value: CanvasCompositor.maxFramesInFlight)

    public init(device: MTLDevice? = nil) throws {
        let context = try MetalContext.shared(device: device)
        self.context = context
        // Trilinear over the mip levels, no anisotropy: a quad drawn smaller than its texture reads the levels `generateMipmaps` made.
        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let sampler = context.device.makeSamplerState(descriptor: samplerDescriptor) else {
            throw LumenEngineError.shaderLibrary("Compositor sampler creation failed.")
        }
        self.sampler = sampler
        let unusedDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 1, height: 1, mipmapped: false)
        unusedDescriptor.usage = .shaderRead
        guard let unused = context.device.makeTexture(descriptor: unusedDescriptor) else {
            throw LumenEngineError.commandBuffer("Compositor placeholder texture was not created.")
        }
        unused.label = "LumenEngine.compositor.unused"
        self.unusedTexture = unused
        self.pipelineSRGB = try context.pipelines.pipeline(
            entry: "fragmentCompositeQuad", format: .bgra8Unorm_srgb, blend: true, vertexEntry: "vertexCompositeQuad")
        self.pipelineHalf = try context.pipelines.pipeline(
            entry: "fragmentCompositeQuad", format: .rgba16Float, blend: true, vertexEntry: "vertexCompositeQuad")
    }

    /// Draws the page background and the quads, back to front, in ONE render pass.
    /// - Requires: every texture is `bgra8Unorm_srgb` or `rgba16Float`, readable by a shader, on this device. A texture of another device
    ///   is `LumenEngineError.scene`.
    /// - Requires: every texture is fully written before the call: the caller hands a texture over only after the command buffer
    ///   that rendered it has completed.
    /// - Ensures: the whole target is written: `background` (linear Display P3) where no quad is.
    /// - Ensures (I-REN-10, exact copy): when the texture AND the target are `bgra8Unorm_srgb`, the texture is opaque (alpha 255
    ///   everywhere), `opacity == 1`, and `rect` has the texture's pixel size at a whole-pixel origin, every target pixel inside
    ///   `rect` equals the texture pixel byte for byte. The body must use a path with no decode/encode drift for that case: nearest
    ///   sampling with the pipeline writing the sampled value back unchanged, or a blit. A path that decodes sRGB to linear
    ///   and encodes it again is not allowed there.
    /// - Ensures (everything else): a texture holds premultiplied alpha and is blended source-over onto what is behind it (the
    ///   background, or an earlier quad), scaled by `opacity`. `placeholder` is drawn only for a nil texture. A `rect` with a
    ///   fractional origin is drawn bilinear. A smaller `rect` is drawn with trilinear filtering over the mip levels
    ///   when the texture has them, else bilinear; the mip levels are whatever `generateMipmaps` produced (for an sRGB
    ///   format: averaged in linear light). A larger `rect` is drawn bilinear.
    /// - Ensures: quads outside the target cost no fragment work; no texture is retained after the call returns
    ///   beyond the command buffer's lifetime.
    /// - Ensures: `target` `.drawable` is presented by this call the same way `ShaderRenderer.renderFrame(to:delta:)`
    ///   presents; `.texture` is not.
    /// - Throws: `LumenEngineError.invalidSize` for an empty target; a wrong texture pixel format
    ///   is `LumenEngineError.scene`, a failed pipeline `.shaderLibrary` or `.missingFunction`, a failed command
    ///   buffer `.commandBuffer`.
    ///
    /// The exact copy is the shader's `mode == 1`: a nearest `read` of the texel under the pixel, written through the blend
    /// with source factor one. For an opaque texel the blend is `src * 1 + dst * 0`, so the sRGB value comes back unchanged
    /// (`CanvasCompositorTests.testOneToOneCopyIsExactForEveryByteValue` shows it for every byte on the test GPU). A blit
    /// would break the back-to-front order against later quads and cannot write a drawable with `framebufferOnly`.
    public func draw(_ quads: [CompositeQuad], background: SIMD4<Float>, to target: RenderDestination) throws {
        let texture: any MTLTexture
        let drawable: CAMetalDrawable?
        switch target {
        case .texture(let value): (texture, drawable) = (value, nil)
        case .drawable(let value): (texture, drawable) = (value.texture, value)
        }
        guard texture.width > 0, texture.height > 0 else { throw LumenEngineError.invalidSize(texture.width, texture.height) }
        try validate(quads)
        let pipeline = try pipeline(for: texture.pixelFormat)
        guard let commands = context.commandQueue.makeCommandBuffer() else {
            throw LumenEngineError.commandBuffer("The queue did not make a command buffer.")
        }
        commands.label = "LumenEngine.compositor"
        try encode(quads, background: background, target: texture, pipeline: pipeline, commands: commands)
        try finish(commands, presenting: drawable)
    }

    /// A texture for one cached frame: `bgra8Unorm_srgb`, private storage, render target and shader read, with a full
    /// mip chain when `mipmapped`.
    /// - Throws: `LumenEngineError.invalidSize` if a side is below 1; `.commandBuffer` if the device cannot allocate.
    public func makeFrameTexture(width: Int, height: Int, mipmapped: Bool) throws -> any MTLTexture {
        guard width >= 1, height >= 1 else { throw LumenEngineError.invalidSize(width, height) }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: mipmapped)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        guard let texture = context.device.makeTexture(descriptor: descriptor) else {
            throw LumenEngineError.commandBuffer("Frame texture \(width)x\(height) was not created.")
        }
        texture.label = "LumenEngine.frame.\(width)x\(height)"
        return texture
    }

    /// Fills the mip levels of a frame texture from its level 0 (a blit; call after each render into it).
    /// - Requires: `texture` has more than one mip level and is on this device.
    /// - Throws: `LumenEngineError.commandBuffer` if the blit fails.
    public func generateMipmaps(for texture: any MTLTexture) throws {
        guard texture.mipmapLevelCount > 1 else { return }
        guard let commands = context.commandQueue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
            throw LumenEngineError.commandBuffer("The queue did not make a blit encoder.")
        }
        commands.label = "LumenEngine.compositor.mips"
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw LumenEngineError.commandBuffer(error.localizedDescription) }
    }

    // MARK: Steps of draw

    private func validate(_ quads: [CompositeQuad]) throws {
        for quad in quads {
            guard let texture = quad.texture else { continue }
            guard texture.device.registryID == context.device.registryID else {
                throw LumenEngineError.scene("A compositor texture belongs to another device.")
            }
            guard texture.pixelFormat == .bgra8Unorm_srgb || texture.pixelFormat == .rgba16Float else {
                throw LumenEngineError.scene("A compositor texture must be bgra8Unorm_srgb or rgba16Float, not \(texture.pixelFormat).")
            }
            guard texture.usage.contains(.shaderRead) else {
                throw LumenEngineError.scene("A compositor texture must be readable by a shader.")
            }
        }
    }

    /// The prebuilt pipeline of a target format; any other format is built (and cached) on demand.
    private func pipeline(for format: MTLPixelFormat) throws -> MTLRenderPipelineState {
        switch format {
        case .bgra8Unorm_srgb: return pipelineSRGB
        case .rgba16Float: return pipelineHalf
        default:
            return try context.pipelines.pipeline(entry: "fragmentCompositeQuad", format: format, blend: true, vertexEntry: "vertexCompositeQuad")
        }
    }

    /// One render pass: clear to the background, then one draw per quad that reaches the target.
    private func encode(_ quads: [CompositeQuad], background: SIMD4<Float>, target: any MTLTexture,
                        pipeline: MTLRenderPipelineState, commands: MTLCommandBuffer) throws {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(background.x), green: Double(background.y), blue: Double(background.z), alpha: Double(background.w))
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            throw LumenEngineError.commandBuffer("The compositor render encoder was not created.")
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentSamplerState(sampler, index: 0)
        for quad in quads {
            guard var block = Self.uniforms(for: quad, target: target) else { continue }
            withUnsafeBytes(of: &block) { bytes in
                guard let base = bytes.baseAddress else { return }
                encoder.setVertexBytes(base, length: bytes.count, index: 0)
                encoder.setFragmentBytes(base, length: bytes.count, index: 0)
            }
            encoder.setFragmentTexture(quad.texture ?? unusedTexture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
    }

    /// A drawable frame is pipelined like `PassExecutor.render`: present, queue up to three frames, do not wait. A texture is waited for.
    private func finish(_ commands: MTLCommandBuffer, presenting drawable: CAMetalDrawable?) throws {
        if let drawable {
            commands.present(drawable)
            framesInFlight.wait()
            commands.addCompletedHandler { [framesInFlight] _ in framesInFlight.signal() }
            commands.commit()
            return
        }
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw LumenEngineError.commandBuffer(error.localizedDescription) }
    }

    /// The block for one quad, or nil when the quad draws nothing: an empty or non-finite rect, or a rect (with its outline) off the target.
    static func uniforms(for quad: CompositeQuad, target: any MTLTexture) -> CompositeQuadUniforms? {
        let rect = quad.rect.standardized
        let outline = quad.outlineWidth > 0 ? CGFloat(quad.outlineWidth) : 0
        let outer = rect.insetBy(dx: -outline, dy: -outline)
        guard rect.width > 0, rect.height > 0, outer.minX.isFinite, outer.maxX.isFinite, outer.minY.isFinite, outer.maxY.isFinite,
              outer.maxX > 0, outer.minX < CGFloat(target.width), outer.maxY > 0, outer.minY < CGFloat(target.height) else { return nil }
        let mode = Self.mode(of: quad, rect: rect, target: target)
        return CompositeQuadUniforms(
            outer: SIMD4(Float(outer.minX), Float(outer.minY), Float(outer.maxX), Float(outer.maxY)),
            inner: SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.maxX), Float(rect.maxY)),
            color: quad.placeholder,
            outlineColor: outline > 0 ? quad.outlineColor : .zero,
            params: SIMD4(Float(target.width), Float(target.height), min(max(quad.opacity, 0), 1), mode.rawValue))
    }

    /// The exact-copy conditions of I-REN-10 that the CPU can see. Opacity of the texels needs no check: the path blends source-over.
    private static func mode(of quad: CompositeQuad, rect: CGRect, target: any MTLTexture) -> CompositeQuadUniforms.Mode {
        guard let texture = quad.texture else { return .placeholder }
        let sameSize = rect.width == CGFloat(texture.width) && rect.height == CGFloat(texture.height)
        let wholeOrigin = rect.minX == rect.minX.rounded() && rect.minY == rect.minY.rounded()
        let srgb = texture.pixelFormat == .bgra8Unorm_srgb && target.pixelFormat == .bgra8Unorm_srgb
        return srgb && quad.opacity == 1 && sameSize && wholeOrigin ? .exactCopy : .sampled
    }
}
