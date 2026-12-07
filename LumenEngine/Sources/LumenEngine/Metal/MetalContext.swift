import Synchronization
import Foundation
import Metal
import simd

public enum LumenEngineError: Error, CustomStringConvertible {
    case noMetalDevice
    case shaderLibrary(String)
    case scene(String)
    case invalidSize(Int, Int)
    case missingFunction(String)
    case hazard(String)
    case commandBuffer(String)
    case readback(String)

    public var description: String {
        switch self {
        case .noMetalDevice:
            return "No Metal device is available."
        case .shaderLibrary(let message):
            return "Shader library failed: \(message)"
        case .scene(let message):
            return "Scene failed: \(message)"
        case .invalidSize(let width, let height):
            return "Render size \(width)x\(height) is not valid."
        case .missingFunction(let name):
            return "Metal function \(name) is missing."
        case .hazard(let message):
            return "Pass hazard: \(message)"
        case .commandBuffer(let message):
            return "Command buffer failed: \(message)"
        case .readback(let message):
            return "Readback failed: \(message)"
        }
    }
}

/// Device, queue, and shader library. Working space is linear Display P3. Frames are SDR.
/// Renderers on one device share one context: `shared(device:)`. The library loads once and
/// pipelines compile once, so a new renderer (a scene switch) starts without that cost.
final class MetalContext: @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let library: MTLLibrary
    let pipelines: PipelineCache
    /// Photos, rasters and shape fields on the GPU, shared by every renderer on this device.
    let mediaTextures = MediaTextureCache()
    /// Outline buffers of the `.svg` Glass shapes (I-VEC-LIVE), shared by every renderer on this device.
    let vectorShapes = VectorBufferCache()
    let linearClamp: MTLSamplerState
    let nearestClamp: MTLSamplerState
    let linearRepeat: MTLSamplerState
    let nearestRepeat: MTLSamplerState
    let workingSpace: ColorWorkingSpace = .linearDisplayP3
    let rttPixelFormat: MTLPixelFormat = .rgba16Float
    let previewPixelFormat: MTLPixelFormat = .bgra8Unorm_srgb

    init(device: MTLDevice? = nil) throws {
        guard let device = device ?? MTLCreateSystemDefaultDevice() else {
            throw LumenEngineError.noMetalDevice
        }
        guard let queue = device.makeCommandQueue() else {
            throw LumenEngineError.shaderLibrary("The device did not make a command queue.")
        }
        self.device = device
        self.commandQueue = queue
        self.library = try MetalContext.loadLibrary(device: device)
        self.pipelines = PipelineCache(device: device, library: library)
        self.linearClamp = try MetalContext.sampler(device: device, linear: true, clamp: true)
        self.nearestClamp = try MetalContext.sampler(device: device, linear: false, clamp: true)
        self.linearRepeat = try MetalContext.sampler(device: device, linear: true, clamp: false)
        self.nearestRepeat = try MetalContext.sampler(device: device, linear: false, clamp: false)
    }

    private static let sharedContexts = Mutex<[UInt64: MetalContext]>([:])

    /// The context for `device` (or the system default device). The first call makes it.
    static func shared(device: MTLDevice? = nil) throws -> MetalContext {
        guard let device = device ?? MTLCreateSystemDefaultDevice() else {
            throw LumenEngineError.noMetalDevice
        }
        return try sharedContexts.withLock { contexts in
            if let existing = contexts[device.registryID] { return existing }
            let made = try MetalContext(device: device)
            contexts[device.registryID] = made
            return made
        }
    }

    func makeBuffer(length: Int) -> MTLBuffer? {
        device.makeBuffer(length: length, options: .storageModeShared)
    }

    /// GPU `sizeof(AlignProbe)` and member offsets. The Swift packer must match these numbers.
    func measureAlignProbe() throws -> (byteSize: UInt32, offsets: [UInt32]) {
        guard let function = library.makeFunction(name: "kernelAlignProbe") else {
            throw LumenEngineError.missingFunction("kernelAlignProbe")
        }
        let pipeline = try device.makeComputePipelineState(function: function)
        guard let out = device.makeBuffer(length: 6 * MemoryLayout<UInt32>.stride, options: .storageModeShared),
              let probe = device.makeBuffer(length: 64, options: .storageModeShared),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw LumenEngineError.commandBuffer("Align probe allocation failed.")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(out, offset: 0, index: 0)
        encoder.setBuffer(probe, offset: 0, index: 1)
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error {
            throw LumenEngineError.commandBuffer(error.localizedDescription)
        }
        let words = out.contents().bindMemory(to: UInt32.self, capacity: 6)
        return (words[0], [words[1], words[2], words[3], words[4]])
    }

    private static func libraryBundles() -> [Bundle] {
        let host = Bundle(for: MetalContext.self)
        var bundles = [host]
        let names = ["LumenEngine_LumenEngine", "LumenEngine"]
        for name in names {
            if let url = host.url(forResource: name, withExtension: "bundle"),
               let nested = Bundle(url: url) {
                bundles.append(nested)
            }
        }
        if let resourceURL = host.resourceURL {
            let folder = resourceURL
            if let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                for url in items where url.pathExtension == "bundle" {
                    if let nested = Bundle(url: url) {
                        bundles.append(nested)
                    }
                }
            }
        }
        return bundles
    }

    /// Loads the `default.metallib` that the build compiles from the package's `.metal` files.
    /// The engine does not compile shader source at runtime: Apple's "Shader libraries" guide says to
    /// compile shaders at build time and load the precompiled library, so a missing library is a build error.
    private static func loadLibrary(device: MTLDevice) throws -> MTLLibrary {
        let bundles = libraryBundles()
        for bundle in bundles {
            if let compiled = try? device.makeDefaultLibrary(bundle: bundle),
               compiled.makeFunction(name: "vertexFullscreen") != nil,
               compiled.makeFunction(name: "fragment_SolidColor") != nil {
                return compiled
            }
        }
        let searched = bundles.map { $0.bundleURL.lastPathComponent }.joined(separator: ", ")
        throw LumenEngineError.shaderLibrary(
            "No default.metallib with the engine shaders was found (searched: \(searched)). "
                + "Build the package with Xcode or `swift build` so the Metal compiler makes the library.")
    }

    private static func sampler(device: MTLDevice, linear: Bool, clamp: Bool) throws -> MTLSamplerState {
        let descriptor = MTLSamplerDescriptor()
        descriptor.minFilter = linear ? .linear : .nearest
        descriptor.magFilter = linear ? .linear : .nearest
        // Photos are mipmapped, so a 6000 px picture shrunk to a banner does not alias.
        descriptor.mipFilter = linear ? .linear : .notMipmapped
        descriptor.maxAnisotropy = linear ? 8 : 1
        descriptor.sAddressMode = clamp ? .clampToEdge : .repeat
        descriptor.tAddressMode = clamp ? .clampToEdge : .repeat
        guard let sampler = device.makeSamplerState(descriptor: descriptor) else {
            throw LumenEngineError.shaderLibrary("Sampler creation failed.")
        }
        return sampler
    }
}
