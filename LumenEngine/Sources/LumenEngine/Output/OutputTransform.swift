import Foundation
import Metal
import simd

/// How a linear Display P3 frame is encoded for a file, an encoder, or a display (`05` §4).
public struct OutputEncoding: Hashable, Codable, Sendable {
    public enum Transfer: String, Codable, Sendable { case linear, sRGB, bt709, pq, hlg }
    public enum Gamut: String, Codable, Sendable { case displayP3, rec709, rec2020 }
    /// `aces` is the library's ACES curve applied here, after the supersample resolve, instead of baked into the
    /// frame (`ShaderRenderer.appliesSceneToneMap = false`). `none` keeps scene-referred values (no clip).
    public enum ToneMap: String, Codable, Sendable { case clamp, neutral, none, aces }
    public enum Alpha: Hashable, Codable, Sendable {
        /// Composite over a linear P3 background color; output alpha is 1.
        case opaque(red: Float, green: Float, blue: Float)
        /// Keep alpha; color stays premultiplied.
        case premultiplied
        /// Keep alpha; color is divided by alpha (PNG, TIFF, ProRes 4444).
        case straight
    }

    public var transfer: Transfer
    public var gamut: Gamut
    public var toneMap: ToneMap
    public var alpha: Alpha
    /// Add ±1 LSB triangular noise at this bit depth. nil = no dither.
    public var ditherBits: Int?
    /// PQ only: nits for linear 1.0 (BT.2408 reference white).
    public var hdrReferenceWhite: Float

    public init(transfer: Transfer, gamut: Gamut = .displayP3, toneMap: ToneMap = .clamp,
                alpha: Alpha = .opaque(red: 0, green: 0, blue: 0), ditherBits: Int? = nil,
                hdrReferenceWhite: Float = 203) {
        self.transfer = transfer
        self.gamut = gamut
        self.toneMap = toneMap
        self.alpha = alpha
        self.ditherBits = ditherBits
        self.hdrReferenceWhite = hdrReferenceWhite
    }

    /// Linear P3 → destination primaries.
    var gamutMatrix: simd_float3x3 {
        switch gamut {
        case .displayP3:
            return matrix_identity_float3x3
        case .rec709:
            return simd_float3x3(rows: [
                SIMD3(1.2249401, -0.2249404, 0.0),
                SIMD3(-0.0420569, 1.0420571, 0.0),
                SIMD3(-0.0196376, -0.0786361, 1.0982735)
            ])
        case .rec2020:
            return simd_float3x3(rows: [
                SIMD3(0.7538330, 0.1985974, 0.0475696),
                SIMD3(0.0457438, 0.9417772, 0.0124789),
                SIMD3(-0.0012103, 0.0176017, 0.9836086)
            ])
        }
    }
}

/// GPU output transform. One compute pass from the engine's `rgba16Float` frame to the
/// destination texture: `rgba8Unorm`, `bgra8Unorm`, `rgba16Unorm`, `rgba16Float`, `rgba32Float`,
/// or a texture that wraps a `CVPixelBuffer`.
public final class OutputTransform: @unchecked Sendable {
    public let device: MTLDevice
    private let pipeline: MTLComputePipelineState

    public init(device: MTLDevice) throws {
        self.device = device
        let library = try EngineShaderLibrary.load(device: device, requiring: "output_transform")
        guard let function = library.makeFunction(name: "output_transform") else {
            throw LumenEngineError.missingFunction("output_transform")
        }
        pipeline = try device.makeComputePipelineState(function: function)
    }

    /// Encode the transform. `source` must be `supersample` × the destination size on each side.
    /// - Requires: `source` is `rgba16Float` linear Display P3 (I-REN-1).
    /// - Ensures: `destination` holds `encoding.transfer` in `encoding.gamut`; this is the only transfer curve in
    ///   the export path (I-REN-1, I-REN-2). Encodes only; the caller commits `commandBuffer`.
    public func encode(source: MTLTexture, destination: MTLTexture, encoding: OutputEncoding,
                       supersample: Int = 1, frameIndex: Int = 0, commandBuffer: MTLCommandBuffer) throws {
        let n = max(1, supersample)
        guard source.width == destination.width * n, source.height == destination.height * n else {
            throw LumenEngineError.invalidSize(destination.width, destination.height)
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw LumenEngineError.commandBuffer("output transform encoder")
        }
        var params = Params(encoding: encoding, supersample: n, frameIndex: frameIndex)
        encoder.label = "LumenEngine.OutputTransform"
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        encoder.dispatchThreads(MTLSize(width: destination.width, height: destination.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        encoder.endEncoding()
    }

    /// Matches `OutputParams` in `Output.metal`.
    struct Params {
        var background: SIMD4<Float>
        var gamut: simd_float3x3
        var transfer: UInt32
        var toneMap: UInt32
        var compositeBackground: UInt32
        var straightAlpha: UInt32
        var dither: UInt32
        var ditherBits: UInt32
        var supersample: UInt32
        var frameIndex: UInt32
        var hdrReferenceWhite: Float

        init(encoding: OutputEncoding, supersample: Int, frameIndex: Int) {
            switch encoding.alpha {
            case .opaque(let r, let g, let b):
                background = SIMD4(r, g, b, 1); compositeBackground = 1; straightAlpha = 0
            case .premultiplied:
                background = .zero; compositeBackground = 0; straightAlpha = 0
            case .straight:
                background = .zero; compositeBackground = 0; straightAlpha = 1
            }
            gamut = encoding.gamutMatrix
            switch encoding.transfer {
            case .linear: transfer = 0
            case .sRGB: transfer = 1
            case .bt709: transfer = 2
            case .pq: transfer = 3
            case .hlg: transfer = 4
            }
            switch encoding.toneMap {
            case .clamp: toneMap = 0
            case .neutral: toneMap = 1
            case .none: toneMap = 2
            case .aces: toneMap = 3
            }
            dither = encoding.ditherBits == nil ? 0 : 1
            ditherBits = UInt32(min(max(encoding.ditherBits ?? 8, 2), 16))
            self.supersample = UInt32(supersample)
            self.frameIndex = UInt32(truncatingIfNeeded: frameIndex)
            hdrReferenceWhite = encoding.hdrReferenceWhite
        }
    }
}
