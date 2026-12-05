import Foundation
import Metal

/// Fullscreen pipelines keyed by fragment name, pixel format, and blend mode.
/// One cache serves every renderer on a device, so a new renderer does not compile again.
/// The lock guards only the dictionaries. A compile runs outside it, so a background renderer that
/// compiles a new pipeline never makes the live view wait for a pipeline that is already cached.
/// Two threads can compile the same key at once; the first result is kept.
final class PipelineCache: @unchecked Sendable {
    private let device: MTLDevice
    private let library: MTLLibrary
    private let lock = NSLock()
    private var renderCache: [String: MTLRenderPipelineState] = [:]
    private var computeCache: [String: MTLComputePipelineState] = [:]

    init(device: MTLDevice, library: MTLLibrary) {
        self.device = device
        self.library = library
    }

    /// `blend` draws the fragment "over" the target. Every fragment returns premultiplied colour (I-REN-7), so the
    /// one blend is the premultiplied over: source factor one, destination one minus source alpha.
    func pipeline(entry: String, format: MTLPixelFormat, blend: Bool, vertexEntry: String = "vertexFullscreen") throws -> MTLRenderPipelineState {
        let key = vertexEntry == "vertexFullscreen" ? "\(entry)|\(format.rawValue)|\(blend)" : "\(vertexEntry)|\(entry)|\(format.rawValue)|\(blend)"
        if let cached = cachedRender(key) {
            return cached
        }
        guard let vertex = library.makeFunction(name: vertexEntry) else {
            throw LumenEngineError.missingFunction(vertexEntry)
        }
        guard let fragment = library.makeFunction(name: entry) else {
            throw LumenEngineError.missingFunction(entry)
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = format
        if blend, let attachment = descriptor.colorAttachments[0] {
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        lock.lock()
        defer { lock.unlock() }
        if let first = renderCache[key] { return first }
        renderCache[key] = pipeline
        return pipeline
    }

    func compute(name: String) throws -> MTLComputePipelineState {
        if let cached = cachedCompute(name) {
            return cached
        }
        guard let function = library.makeFunction(name: name) else {
            throw LumenEngineError.missingFunction(name)
        }
        let pipeline = try device.makeComputePipelineState(function: function)
        lock.lock()
        defer { lock.unlock() }
        if let first = computeCache[name] { return first }
        computeCache[name] = pipeline
        return pipeline
    }

    private func cachedRender(_ key: String) -> MTLRenderPipelineState? {
        lock.lock()
        defer { lock.unlock() }
        return renderCache[key]
    }

    private func cachedCompute(_ name: String) -> MTLComputePipelineState? {
        lock.lock()
        defer { lock.unlock() }
        return computeCache[name]
    }
}
