import Synchronization
import CoreGraphics
import Foundation
import Metal
import simd

/// How the vector art maps into the square 0…1 SDF field (`07` §4.3).
public enum SDFFit: String, Codable, Sendable {
    /// Letterbox the viewBox, centered, into the middle 90 % of the field. Matches shaders.com `.bin` files.
    case viewBox
    /// Fit the path bounds into the middle (1 − 2 × padding) of the field.
    case content
    /// The viewBox fills the whole field.
    case square
}

public struct SDFCompileOptions: Hashable, Codable, Sendable {
    public enum Format: String, Codable, Sendable {
        case r16Float, r32Float, rgba16Float
        var pixelFormat: MTLPixelFormat {
            switch self {
            case .r16Float: return .r16Float
            case .r32Float: return .r32Float
            case .rgba16Float: return .rgba16Float
            }
        }
    }

    public var resolution: Int
    public var fit: SDFFit
    /// Margin per side for `.content`. `.viewBox` always uses 0.05.
    public var padding: Double
    public var format: Format
    /// Distances clamp to ±maxDistance field widths. The effects read less than 0.35.
    public var maxDistance: Double
    /// Flatten tolerance in texels.
    public var flattenTolerance: Double

    public init(resolution: Int = 1024, fit: SDFFit = .viewBox, padding: Double = 0.05,
                format: Format = .rgba16Float, maxDistance: Double = 1, flattenTolerance: Double = 0.25) {
        self.resolution = resolution
        self.fit = fit
        self.padding = padding
        self.format = format
        self.maxDistance = maxDistance
        self.flattenTolerance = flattenTolerance
    }

    /// The layout of the shaders.com `generate-sdf` output (512², viewBox fit).
    public static let webCompatible = SDFCompileOptions(resolution: 512, fit: .viewBox, format: .r32Float)
}

/// A compiled field. The texture is private storage on the compiler's device.
public struct SDFField: @unchecked Sendable {
    public var texture: MTLTexture
    public var options: SDFCompileOptions
    /// Source units → field UV (0…1, y down).
    public var fitTransform: CGAffineTransform
    /// Shape bounds in field UV. Use it for march boxes; there is no texture scan.
    public var contentBounds: CGRect
    public var segmentCount: Int
    public var gpuMilliseconds: Double
}

/// Compiles vector shapes to signed distance fields on the GPU.
public final class SDFCompiler: @unchecked Sendable {
    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let copy: MTLComputePipelineState
    private let channel0: MTLComputePipelineState

    public init(device: MTLDevice? = nil) throws {
        guard let device = device ?? MTLCreateSystemDefaultDevice() else {
            throw VectorError.gpu("no Metal device")
        }
        guard let queue = device.makeCommandQueue() else {
            throw VectorError.gpu("no command queue")
        }
        self.device = device
        self.queue = queue
        queue.label = "LumenEngine.SDFCompiler"
        let library = try EngineShaderLibrary.load(device: device, requiring: "vectorsdf_distance")
        func make(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else {
                throw VectorError.gpu("\(name) is missing from the shader library")
            }
            return try device.makeComputePipelineState(function: function)
        }
        pipeline = try make("vectorsdf_distance")
        copy = try make("vectorsdf_copy")
        channel0 = try make("vectorsdf_channel0")
    }

    public func compile(_ source: VectorSource, options: SDFCompileOptions = SDFCompileOptions()) throws -> SDFField {
        try compile(source.load(), options: options)
    }

    public func compile(_ shape: VectorShape, options: SDFCompileOptions = SDFCompileOptions()) throws -> SDFField {
        guard (16...8192).contains(options.resolution) else {
            throw VectorError.gpu("resolution \(options.resolution) is outside 16…8192")
        }
        let fit = Self.fitTransform(for: shape, options: options)
        var placed = fit
        guard let placedPath = shape.path.copy(using: &placed) else {
            throw VectorError.empty("the fit transform removed the path")
        }
        let fieldPath = placedPath
        let segments = Self.segments(of: fieldPath, tolerance: options.flattenTolerance / Double(options.resolution))
        guard !segments.isEmpty else { throw VectorError.empty("the path has no segments after flattening") }

        let size = options.resolution
        func makeTexture(_ format: MTLPixelFormat, _ label: String) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                throw VectorError.gpu("allocation failed for \(label) at \(size)²")
            }
            texture.label = "LumenEngine.SDF.\(label)"
            return texture
        }
        // The distance pass writes rgba32Float (distance + gradient); a copy pass converts.
        let working = try makeTexture(.rgba32Float, "working")
        let output = try makeTexture(options.format.pixelFormat, "\(size)")
        guard let segmentBuffer = segments.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }),
              let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw VectorError.gpu("command allocation failed")
        }
        let grid = MTLSize(width: size, height: size, depth: 1)
        func dispatch(_ state: MTLComputePipelineState) {
            let w = state.threadExecutionWidth
            let h = max(1, state.maxTotalThreadsPerThreadgroup / w)
            encoder.setComputePipelineState(state)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        }

        var params = Params(segmentCount: UInt32(segments.count), width: UInt32(size),
                            height: UInt32(size), maxDistance: Float(options.maxDistance))
        encoder.setBuffer(segmentBuffer, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 1)
        encoder.setTexture(working, index: 0)
        dispatch(pipeline)

        encoder.setTexture(working, index: 0)
        encoder.setTexture(output, index: 1)
        dispatch(copy)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw VectorError.gpu(error.localizedDescription) }
        let gpuMs = (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000
        return SDFField(texture: output, options: options, fitTransform: fit,
                        contentBounds: fieldPath.boundingBoxOfPath, segmentCount: segments.count,
                        gpuMilliseconds: gpuMs)
    }

    /// Distances (channel 0) as floats, row 0 at the top. For tests, `.bin` export, and tracing.
    public func readDistances(_ field: SDFField) throws -> [Float] {
        let size = field.texture.width
        let staging = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: size, height: size, mipmapped: false)
        staging.usage = [.shaderRead, .shaderWrite]
        staging.storageMode = .shared
        guard let readable = device.makeTexture(descriptor: staging) else { throw VectorError.gpu("staging texture") }
        try copyChannel0(from: field.texture, to: readable)
        var values = [Float](repeating: 0, count: size * size)
        values.withUnsafeMutableBytes { raw in
            readable.getBytes(raw.baseAddress!, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        }
        return values
    }

    // MARK: Geometry

    static func fitTransform(for shape: VectorShape, options: SDFCompileOptions) -> CGAffineTransform {
        let box: CGRect
        let margin: CGFloat
        switch options.fit {
        case .viewBox: box = shape.viewBox; margin = 0.05
        case .content: box = shape.path.boundingBoxOfPath; margin = CGFloat(options.padding)
        case .square: box = shape.viewBox; margin = 0
        }
        guard box.width > 0, box.height > 0 else { return .identity }
        let span = 1 - 2 * margin
        let scale = span / max(box.width, box.height)
        let tx = 0.5 - (box.midX * scale)
        let ty = 0.5 - (box.midY * scale)
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty)
    }

    /// Flatten into closed polylines. Each sub-path is closed so the winding test is exact.
    static func segments(of path: CGPath, tolerance: Double) -> [SIMD4<Float>] {
        let flat = path.flattened(threshold: CGFloat(max(tolerance, 1e-6)))
        var out: [SIMD4<Float>] = []
        var start: CGPoint?
        var last: CGPoint?
        func add(_ a: CGPoint, _ b: CGPoint) {
            if a != b { out.append(SIMD4(Float(a.x), Float(a.y), Float(b.x), Float(b.y))) }
        }
        func close() {
            if let s = start, let l = last { add(l, s) }
        }
        flat.applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint:
                close()
                start = element.points[0]; last = start
            case .addLineToPoint:
                let p = element.points[0]
                if let l = last { add(l, p) }
                last = p
            case .closeSubpath:
                close()
                last = start
            case .addQuadCurveToPoint, .addCurveToPoint:
                // `flattened` returns lines only; keep the end point if a curve slips through.
                let p = element.points[element.type == .addQuadCurveToPoint ? 1 : 2]
                if let l = last { add(l, p) }
                last = p
            @unknown default:
                break
            }
        }
        close()
        return out
    }

    // MARK: GPU helpers

    private func copyChannel0(from source: MTLTexture, to destination: MTLTexture) throws {
        guard let commandBuffer = queue.makeCommandBuffer(), let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw VectorError.gpu("command buffer")
        }
        encoder.setComputePipelineState(channel0)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.dispatchThreads(MTLSize(width: source.width, height: source.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw VectorError.gpu(error.localizedDescription) }
    }

    private struct Params {
        var segmentCount: UInt32
        var width: UInt32
        var height: UInt32
        var maxDistance: Float
    }
}

/// Loads the package metallib. It does not depend on `MetalContext`, so Vector and Output
/// code work in the app, in tests, and in `lumenctl`.
enum EngineShaderLibrary {
    private static let cache = Mutex<[ObjectIdentifier: MTLLibrary]>([:])

    static func load(device: MTLDevice, requiring function: String) throws -> MTLLibrary {
        let key = ObjectIdentifier(device)
        // The lock stays held while a library loads, so two callers never load the same library twice.
        let found: MTLLibrary? = cache.withLock { cache in
            if let cached = cache[key], cached.functionNames.contains(function) { return cached }
            for bundle in candidateBundles() {
                if let library = try? device.makeDefaultLibrary(bundle: bundle), library.functionNames.contains(function) {
                    cache[key] = library
                    return library
                }
            }
            return nil
        }
        if let found { return found }
        throw VectorError.gpu("no metallib with \(function) was found in the package bundle")
    }

    private static func candidateBundles() -> [Bundle] {
        // App: the resource bundle is in Contents/Resources. `swift test` and executables: it sits
        // next to the .xctest bundle or the executable. `Bundle.module` is not used because its
        // accessor stops the process when the bundle is missing.
        var bundles: [Bundle] = []
        let hosts = [Bundle(for: BundleToken.self), Bundle.main]
        for host in hosts {
            bundles.append(host)
            let roots = [host.resourceURL, host.bundleURL, host.bundleURL.deletingLastPathComponent()]
            for root in roots.compactMap({ $0?.resolvingSymlinksInPath() }) {
                let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
                for url in items where url.pathExtension == "bundle" {
                    if let nested = Bundle(url: url) { bundles.append(nested) }
                }
            }
        }
        return bundles
    }

    private final class BundleToken {}
}
