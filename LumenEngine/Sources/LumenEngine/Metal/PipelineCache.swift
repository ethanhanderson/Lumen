import Foundation
import Metal

/// One pipeline a frame can request. `PipelineCache.prewarm` takes a list of these.
enum PipelineKey: Hashable, Sendable {
    /// `vectorShape` sets function constant 0 (`kGlassVectorShape`, I-VEC-LIVE) of the fragment: Glass reads a live outline
    /// instead of a sampled field. It is part of the key, so the two variants are two pipelines.
    /// `variant` sets function constant 1 (`kFragmentVariant`, I-REN-14): the feature mask of `FragmentVariant`.
    case render(entry: String, format: MTLPixelFormat, blend: Bool, vertexEntry: String = "vertexFullscreen", vectorShape: Bool = false,
                variant: UInt32 = 0)
    case compute(name: String)
}

/// Fullscreen pipelines keyed by fragment name, pixel format, and blend mode.
/// One cache serves every renderer on a device, so a new renderer does not compile again.
/// The lock guards only the dictionaries. A compile runs outside it, so a background renderer that
/// compiles a new pipeline never makes the live view wait for a pipeline that is already cached.
/// Two threads can compile the same key at once; the first result is kept.
/// `prewarm` compiles a list of keys on worker threads, several at once. A lookup that
/// finds a key still compiling does not wait: it compiles the key itself, and the first result is kept.
final class PipelineCache: @unchecked Sendable {
    private let device: MTLDevice
    private let library: MTLLibrary
    private let lock = NSLock()
    private var renderCache: [PipelineKey: MTLRenderPipelineState] = [:]
    private var computeCache: [PipelineKey: MTLComputePipelineState] = [:]
    /// Keys a `prewarm` compile has started and not finished.
    private var inFlight: Set<PipelineKey> = []
    private var misses = 0
    private let idle = DispatchGroup()

    init(device: MTLDevice, library: MTLLibrary) {
        self.device = device
        self.library = library
    }

    /// `blend` draws the fragment "over" the target. Every fragment returns premultiplied colour (I-REN-7), so the
    /// one blend is the premultiplied over: source factor one, destination one minus source alpha.
    func pipeline(entry: String, format: MTLPixelFormat, blend: Bool, vertexEntry: String = "vertexFullscreen", vectorShape: Bool = false,
                  variant: UInt32 = 0) throws -> MTLRenderPipelineState {
        let key = PipelineKey.render(entry: entry, format: format, blend: blend, vertexEntry: vertexEntry, vectorShape: vectorShape, variant: variant)
        if let cached = cachedRender(key) {
            return cached
        }
        countMiss()
        let pipeline = try device.makeRenderPipelineState(descriptor: try renderDescriptor(
            entry: entry, format: format, blend: blend, vertexEntry: vertexEntry, vectorShape: vectorShape, variant: variant))
        return storeRender(pipeline, for: key)
    }

    func compute(name: String) throws -> MTLComputePipelineState {
        let key = PipelineKey.compute(name: name)
        if let cached = cachedCompute(key) {
            return cached
        }
        countMiss()
        guard let function = library.makeFunction(name: name) else {
            throw LumenEngineError.missingFunction(name)
        }
        let pipeline = try device.makeComputePipelineState(function: function)
        return storeCompute(pipeline, for: key)
    }

    /// Starts the compile of every key that is neither cached nor already compiling, and returns at once.
    /// - Ensures: the caller does not wait for a compile. A key whose function is not in the library is skipped (the first
    ///   `pipeline` or `compute` call for it throws, as before). A failed compile is dropped, and the first lookup compiles it again.
    func prewarm(_ keys: [PipelineKey]) {
        let fresh: [PipelineKey] = lock.withLock {
            var started: [PipelineKey] = []
            for key in keys where renderCache[key] == nil && computeCache[key] == nil && !inFlight.contains(key) {
                inFlight.insert(key)
                idle.enter()
                started.append(key)
            }
            return started
        }
        guard !fresh.isEmpty else { return }
        Self.workers.async { [self] in
            DispatchQueue.concurrentPerform(iterations: fresh.count) { index in
                compile(fresh[index])
            }
        }
    }

    private static let workers = DispatchQueue(label: "LumenEngine.pipelineCache.prewarm", qos: .userInitiated)

    /// Keys that `prewarm` has started and not finished (tests).
    var prewarmInFlight: Int {
        lock.withLock { inFlight.count }
    }

    /// Pipelines that a `pipeline` or `compute` call compiled itself, because the key was not cached (tests).
    var lookupMisses: Int {
        lock.withLock { misses }
    }

    func resetLookupMisses() {
        lock.withLock { misses = 0 }
    }

    /// Blocks until every started `prewarm` compile has finished (tests).
    func waitForPrewarm() {
        idle.wait()
    }

    // MARK: Compile

    /// One compile on a worker thread. The synchronous Metal call is used on purpose: the asynchronous
    /// `makeRenderPipelineState(descriptor:completionHandler:)` made synchronous compiles on other threads wait for
    /// ever (see CAVEATS), so the concurrency comes from GCD, not from the driver.
    private func compile(_ key: PipelineKey) {
        defer { finish(key) }
        switch key {
        case .render(let entry, let format, let blend, let vertexEntry, let vectorShape, let variant):
            guard let descriptor = try? renderDescriptor(entry: entry, format: format, blend: blend, vertexEntry: vertexEntry,
                                                          vectorShape: vectorShape, variant: variant),
                  let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return }
            _ = storeRender(pipeline, for: key)
        case .compute(let name):
            guard let function = library.makeFunction(name: name),
                  let pipeline = try? device.makeComputePipelineState(function: function) else { return }
            _ = storeCompute(pipeline, for: key)
        }
    }

    private func finish(_ key: PipelineKey) {
        lock.withLock { _ = inFlight.remove(key) }
        idle.leave()
    }

    /// Pipeline Metal docs: `MTLLibrary.makeFunction(name:constantValues:)` and `MTLFunctionConstantValues.setConstantValue(_:type:index:)`.
    private func renderDescriptor(entry: String, format: MTLPixelFormat, blend: Bool, vertexEntry: String, vectorShape: Bool,
                                  variant: UInt32) throws -> MTLRenderPipelineDescriptor {
        guard let vertex = library.makeFunction(name: vertexEntry) else {
            throw LumenEngineError.missingFunction(vertexEntry)
        }
        // Function constant 0 is `kGlassVectorShape`. A function that declares a constant cannot build a pipeline without
        // `constantValues`, so every fragment is specialized; a function without that constant ignores the value (no error).
        let constants = MTLFunctionConstantValues()
        var vector = vectorShape
        constants.setConstantValue(&vector, type: .bool, index: 0)
        // Function constant 1 is `kFragmentVariant` (I-REN-14). 0 for a fragment without variants, which does not read it.
        var mask = variant
        constants.setConstantValue(&mask, type: .uint, index: 1)
        guard let fragment = try? library.makeFunction(name: entry, constantValues: constants) else {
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
        return descriptor
    }

    // MARK: Storage

    private func storeRender(_ pipeline: MTLRenderPipelineState, for key: PipelineKey) -> MTLRenderPipelineState {
        lock.lock()
        defer { lock.unlock() }
        if let first = renderCache[key] { return first }
        renderCache[key] = pipeline
        return pipeline
    }

    private func storeCompute(_ pipeline: MTLComputePipelineState, for key: PipelineKey) -> MTLComputePipelineState {
        lock.lock()
        defer { lock.unlock() }
        if let first = computeCache[key] { return first }
        computeCache[key] = pipeline
        return pipeline
    }

    private func countMiss() {
        lock.withLock { misses += 1 }
    }

    private func cachedRender(_ key: PipelineKey) -> MTLRenderPipelineState? {
        lock.lock()
        defer { lock.unlock() }
        return renderCache[key]
    }

    private func cachedCompute(_ key: PipelineKey) -> MTLComputePipelineState? {
        lock.lock()
        defer { lock.unlock() }
        return computeCache[key]
    }
}
