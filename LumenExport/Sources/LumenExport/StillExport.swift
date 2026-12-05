import CoreGraphics
import Foundation
import ImageIO
import Metal
import LumenEngine
import UniformTypeIdentifiers

/// One still frame. The default is a 16-bit Display P3 PNG with no alpha, composited over the scene background.
public struct StillJob: Sendable {
    public var scene: SceneSource
    public var output: URL
    /// Design size; the file is `width × scale` by `height × scale`.
    public var width: Int
    public var height: Int
    public var scale: Int
    /// Scene time in seconds.
    public var time: Double
    public var format: StillFormat
    public var color: StillColor
    /// Keep alpha (straight in the file). Not for `jpeg`.
    public var alpha: Bool
    public var jpegQuality: Double
    /// Render at `supersample ×` the output size and average down: 1, 2, or 4.
    public var supersample: Int
    /// `.clamp` follows the scene (ACES when `canvas.toneMapping` asks for it); another value overrides it.
    public var toneMap: OutputEncoding.ToneMap
    public var edits: [SceneEdit]

    public init(scene: SceneSource, output: URL, width: Int = 1920, height: Int = 1080, scale: Int = 1, time: Double = 0,
                format: StillFormat = .png16, color: StillColor = .displayP3, alpha: Bool = false,
                jpegQuality: Double = 0.95, supersample: Int = 1, toneMap: OutputEncoding.ToneMap = .clamp,
                edits: [SceneEdit] = []) {
        self.scene = scene
        self.output = output
        self.width = width
        self.height = height
        self.scale = scale
        self.time = time
        self.format = format
        self.color = color
        self.alpha = alpha
        self.jpegQuality = jpegQuality
        self.supersample = supersample
        self.toneMap = toneMap
        self.edits = edits
    }

    public var outputWidth: Int { width * scale }
    public var outputHeight: Int { height * scale }

    /// - Ensures: returns only if `scale` is in 1...4, `supersample` is 1, 2, or 4, the output and supersampled
    ///   sizes are in 16...16384, `time` is finite and >= 0, `linearDisplayP3` goes with `tiff16f` or `exrHalf`,
    ///   and `alpha` is not set for `jpeg`.
    /// - Throws: `ExportError.options` naming the first broken rule.
    public func validate() throws {
        guard (1...4).contains(scale) else { throw ExportError.options("scale must be 1…4") }
        guard [1, 2, 4].contains(supersample) else { throw ExportError.options("supersample must be 1, 2, or 4") }
        guard (16...16384).contains(outputWidth), (16...16384).contains(outputHeight) else {
            throw ExportError.options("output size \(outputWidth)×\(outputHeight) must be 16…16384 per side")
        }
        guard outputWidth * supersample <= 16384, outputHeight * supersample <= 16384 else {
            throw ExportError.options("the supersampled size is above 16384 per side; lower supersample")
        }
        if color == .linearDisplayP3, format != .tiff16f, format != .exrHalf {
            throw ExportError.options("linearDisplayP3 needs tiff16f or exrHalf")
        }
        if alpha, format == .jpeg { throw ExportError.options("JPEG has no alpha") }
        _ = try validatedTime()
    }

    func validatedTime() throws -> Double {
        guard time.isFinite, time >= 0 else { throw ExportError.options("time must be 0 or more") }
        return time
    }
}

public struct StillReport: Sendable {
    public var output: URL
    public var width: Int
    public var height: Int
    public var format: StillFormat
    public var color: StillColor
    public var seconds: Double
}

public enum StillExporter {
    /// Render one frame at its exact size and write it. Writes beside the target and moves into place, so a failed
    /// export leaves no partial file.
    /// - Requires: `width` and `height` in `16...16384`; `time` finite and `>= 0`.
    /// - Ensures: a 16-bit Display P3 PNG of exactly `width × height` at `output`. See I3, I4.
    /// - Throws: `ExportError` (`options` before any render; `scene`, `render`, `encode` after).
    public static func export(_ job: StillJob) async throws -> StillReport {
        let started = Date()
        try job.validate()
        let scene = try job.scene.load()
        let tone = StillToneMap(job: job, sceneACES: scene.acesToneMap)
        let renderer = try await FrameRenderer(scene: scene, width: job.outputWidth, height: job.outputHeight,
                                               supersample: job.supersample, ringSize: 1, edits: job.edits,
                                               appliesSceneToneMap: tone.appliesSceneToneMap)
        let layout = StillLayout(format: job.format, color: job.color, alpha: job.alpha)
        let encoding = layout.encoding(toneMap: tone.toneMap, background: renderer.background)
        let image = try await renderer.stillImage(at: job.time, encoding: encoding, layout: layout)
        try write(image, format: job.format, quality: job.jpegQuality, to: job.output)
        return StillReport(output: job.output, width: job.outputWidth, height: job.outputHeight, format: job.format,
                           color: job.color, seconds: Date().timeIntervalSince(started))
    }

    private static func fileType(_ format: StillFormat, quality: Double) -> (UTType, [CFString: Any]) {
        switch format {
        case .png8, .png16: return (.png, [:])
        // LZW: lossless.
        case .tiff16, .tiff16f: return (.tiff, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]])
        case .exrHalf: return (.exr, [:])
        case .heif10: return (.heic, [kCGImageDestinationLossyCompressionQuality: quality])
        case .jpeg: return (.jpeg, [kCGImageDestinationLossyCompressionQuality: quality])
        }
    }

    private static func write(_ image: CGImage, format: StillFormat, quality: Double, to url: URL) throws {
        let (type, properties) = fileType(format, quality: quality)
        try asEncodeError { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, type.identifier as CFString, 1, nil) else {
            throw ExportError.encode("ImageIO cannot write \(type.identifier)")
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: temporary)
            throw ExportError.encode("ImageIO failed to write \(url.lastPathComponent)")
        }
        try AtomicOutput.place(temporary, at: url)
    }
}

/// The scene tone map rule for a still. When the scene asks for ACES and the job keeps `.clamp`, the frame stays
/// scene-referred and the output transform applies ACES after the supersample resolve. Linear output keeps the
/// unclipped values (`.none`). Another job tone map overrides the scene.
struct StillToneMap: Equatable {
    var appliesSceneToneMap: Bool
    var toneMap: OutputEncoding.ToneMap

    init(job: StillJob, sceneACES: Bool) {
        let follow = job.toneMap == .clamp
        let aces = sceneACES && follow
        appliesSceneToneMap = !aces
        if !follow {
            toneMap = job.toneMap
        } else if job.color == .linearDisplayP3 {
            toneMap = .none
        } else {
            toneMap = aces ? .aces : .clamp
        }
    }
}

/// The pixel layout and color space of one still format. One `getBytes` copy makes the image; no per-pixel CPU work.
struct StillLayout: Sendable, Equatable {
    var format: StillFormat
    var color: StillColor
    var alpha: Bool

    var pixelFormat: MTLPixelFormat {
        switch format {
        case .png8, .jpeg: .rgba8Unorm
        case .png16, .tiff16, .heif10: .rgba16Unorm
        case .tiff16f, .exrHalf: .rgba16Float
        }
    }

    var bitsPerComponent: Int { pixelFormat == .rgba8Unorm ? 8 : 16 }
    var bytesPerPixel: Int { bitsPerComponent / 2 }
    var isFloat: Bool { pixelFormat == .rgba16Float }

    /// 8-bit files dither at 8 bits; HEIF is written at 10 bits from a 16-bit image.
    var ditherBits: Int? {
        switch format {
        case .png8, .jpeg: 8
        case .heif10: 10
        default: nil
        }
    }

    /// ImageIO drops P3 chromaticities in OpenEXR, so EXR stores linear Rec. 709 primaries with extended range:
    /// negative values keep the P3 colors outside sRGB.
    var isEXR: Bool { format == .exrHalf }

    var colorSpace: CGColorSpace? {
        if isEXR { return CGColorSpace(name: CGColorSpace.extendedLinearSRGB) }
        switch color {
        case .displayP3: return CGColorSpace(name: CGColorSpace.displayP3)
        case .sRGB: return CGColorSpace(name: CGColorSpace.sRGB)
        case .linearDisplayP3: return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        }
    }

    /// The output transform for this layout. The transfer and gamut name the color space of the file (I4).
    func encoding(toneMap: OutputEncoding.ToneMap, background: SIMD4<Float>) -> OutputEncoding {
        // An EXR file is always linear (its color space is extended linear sRGB), so its curve is linear too.
        OutputEncoding(transfer: color == .linearDisplayP3 || isEXR ? .linear : .sRGB,
                       gamut: color == .sRGB || isEXR ? .rec709 : .displayP3,
                       toneMap: toneMap,
                       alpha: alpha ? .straight : .opaque(red: background.x, green: background.y, blue: background.z),
                       ditherBits: ditherBits)
    }

    func image(from texture: MTLTexture) throws -> CGImage {
        let rowBytes = texture.width * bytesPerPixel
        var data = Data(count: rowBytes * texture.height)
        data.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        guard let space = colorSpace, let provider = CGDataProvider(data: data as CFData) else {
            throw ExportError.encode("cannot make the color space or the data provider")
        }
        var info = alpha ? CGImageAlphaInfo.last.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        if bitsPerComponent == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        if isFloat { info |= CGBitmapInfo.floatComponents.rawValue }
        guard let image = CGImage(width: texture.width, height: texture.height, bitsPerComponent: bitsPerComponent,
                                  bitsPerPixel: bytesPerPixel * 8, bytesPerRow: rowBytes, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else {
            throw ExportError.encode("cannot make a CGImage for \(format.rawValue)")
        }
        return image
    }
}
