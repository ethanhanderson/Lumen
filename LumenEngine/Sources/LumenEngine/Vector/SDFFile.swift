import CoreGraphics
import CryptoKit
import Foundation
import Metal

/// SDF files: the shaders.com web `.bin` (read and write) and the engine cache `.sdfc` (`07` §2, §4.6).
public enum SDFFile {
    public static let webSize = 512

    // MARK: Web .bin

    /// Decode a web `.bin`. Compact = UInt16 (`v / 32767.5 − 1`), legacy = Float32. Row 0 is the top.
    public static func readWebBin(_ data: Data) throws -> (size: Int, distances: [Float]) {
        let pixels = webSize * webSize
        if data.count == pixels * 2 {
            var out = [Float](repeating: 0, count: pixels)
            data.withUnsafeBytes { raw in
                for i in 0..<pixels {
                    let v = UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self))
                    out[i] = Float(v) / 32767.5 - 1
                }
            }
            return (webSize, out)
        }
        if data.count == pixels * 4 {
            var out = [Float](repeating: 0, count: pixels)
            data.withUnsafeBytes { raw in
                for i in 0..<pixels {
                    out[i] = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
                }
            }
            return (webSize, out)
        }
        throw VectorError.file("a web .bin has \(pixels * 2) or \(pixels * 4) bytes, not \(data.count). The file may be the SVG itself.")
    }

    /// Encode distances (512², field units) in the compact web format.
    public static func webBin(distances: [Float]) throws -> Data {
        guard distances.count == webSize * webSize else {
            throw VectorError.file("a web .bin needs \(webSize * webSize) values, not \(distances.count)")
        }
        var data = Data(count: distances.count * 2)
        data.withUnsafeMutableBytes { raw in
            for (i, d) in distances.enumerated() {
                let clamped = min(max(Double(d), -1), 1)
                let v = UInt16(min(max((clamped + 1) * 32767.5, 0), 65535).rounded())
                raw.storeBytes(of: v.littleEndian, toByteOffset: i * 2, as: UInt16.self)
            }
        }
        return data
    }

    /// Upload distances as an `r32Float` texture (private storage) on `device`.
    public static func texture(distances: [Float], size: Int, device: MTLDevice) throws -> MTLTexture {
        guard distances.count == size * size else { throw VectorError.file("distance count does not match \(size)²") }
        let shared = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: size, height: size, mipmapped: false)
        shared.usage = [.shaderRead]
        shared.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: shared) else { throw VectorError.file("texture allocation") }
        distances.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: size * 4)
        }
        texture.label = "LumenEngine.SDF.bin"
        return texture
    }

    // MARK: Engine cache .sdfc

    /// Header for `.sdfc`: magic "SDFC", version, format, size, fit transform, content bounds, segments.
    public struct CacheHeader: Equatable, Sendable {
        public var format: SDFCompileOptions.Format
        public var width: Int
        public var height: Int
        public var fitTransform: CGAffineTransform
        public var contentBounds: CGRect
        public var segmentCount: Int
    }

    static let magic: [UInt8] = Array("SDFC".utf8)
    static let version: UInt16 = 1

    /// Write a field as `.sdfc`. The texel data is float32 distance (and gradient for rgba16Float).
    public static func writeCache(_ field: SDFField, compiler: SDFCompiler, to url: URL) throws {
        let distances = try compiler.readDistances(field)
        var data = Data()
        data.append(contentsOf: magic)
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func putF(_ v: CGFloat) { put(Float(v).bitPattern) }
        put(version)
        put(UInt16(formatCode(.r32Float)))
        put(UInt32(field.texture.width))
        put(UInt32(field.texture.height))
        let t = field.fitTransform
        [t.a, t.b, t.c, t.d, t.tx, t.ty].forEach(putF)
        let b = field.contentBounds
        [b.minX, b.minY, b.width, b.height].forEach(putF)
        put(UInt32(field.segmentCount))
        distances.withUnsafeBytes { data.append(contentsOf: $0) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public static func readCache(_ data: Data) throws -> (header: CacheHeader, distances: [Float]) {
        let headerSize = 4 + 2 + 2 + 4 + 4 + 6 * 4 + 4 * 4 + 4
        guard data.count >= headerSize, Array(data.prefix(4)) == magic else { throw VectorError.file("not an .sdfc file") }
        var offset = 4
        func get<T: FixedWidthInteger>(_: T.Type) -> T {
            defer { offset += MemoryLayout<T>.size }
            return T(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
        }
        func getF() -> CGFloat { CGFloat(Float(bitPattern: get(UInt32.self))) }
        let fileVersion = get(UInt16.self)
        guard fileVersion == version else { throw VectorError.file(".sdfc version \(fileVersion) is not \(version)") }
        _ = get(UInt16.self)
        let width = Int(get(UInt32.self)), height = Int(get(UInt32.self))
        let t = CGAffineTransform(a: getF(), b: getF(), c: getF(), d: getF(), tx: getF(), ty: getF())
        let bounds = CGRect(x: getF(), y: getF(), width: getF(), height: getF())
        let segments = Int(get(UInt32.self))
        let count = width * height
        guard data.count == offset + count * 4 else { throw VectorError.file(".sdfc texel data is truncated") }
        var distances = [Float](repeating: 0, count: count)
        _ = distances.withUnsafeMutableBytes { data.copyBytes(to: $0, from: offset..<(offset + count * 4)) }
        let header = CacheHeader(format: .r32Float, width: width, height: height, fitTransform: t,
                                 contentBounds: bounds, segmentCount: segments)
        return (header, distances)
    }

    /// Cache key: SHA-256 of the source bytes, options, and compiler version (`07` §4.6).
    public static func cacheKey(sourceBytes: Data, options: SDFCompileOptions) -> String {
        var hasher = SHA256()
        hasher.update(data: sourceBytes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        hasher.update(data: (try? encoder.encode(options)) ?? Data())
        hasher.update(data: Data("vectorsdf-v\(version)".utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static var defaultCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("Lumen/SDF", isDirectory: true)
    }

    private static func formatCode(_ format: SDFCompileOptions.Format) -> Int {
        switch format { case .r16Float: return 1; case .r32Float: return 2; case .rgba16Float: return 3 }
    }
}

/// Compile with an on-disk cache. A hit skips the GPU compile and uploads the cached field.
public final class SDFCache: @unchecked Sendable {
    public let directory: URL
    public let compiler: SDFCompiler

    public init(compiler: SDFCompiler, directory: URL = SDFFile.defaultCacheDirectory) {
        self.compiler = compiler
        self.directory = directory
    }

    /// `sourceBytes` is the file content the shape came from (it keys the cache).
    public func field(for shape: VectorShape, sourceBytes: Data, options: SDFCompileOptions) throws -> SDFField {
        let key = SDFFile.cacheKey(sourceBytes: sourceBytes, options: options)
        let url = directory.appendingPathComponent("\(key).sdfc")
        if let data = try? Data(contentsOf: url), let cached = try? SDFFile.readCache(data),
           cached.header.width == options.resolution {
            let texture = try SDFFile.texture(distances: cached.distances, size: cached.header.width, device: compiler.device)
            var cachedOptions = options
            cachedOptions.format = .r32Float
            return SDFField(texture: texture, options: cachedOptions, fitTransform: cached.header.fitTransform,
                            contentBounds: cached.header.contentBounds, segmentCount: cached.header.segmentCount,
                            gpuMilliseconds: 0)
        }
        let field = try compiler.compile(shape, options: options)
        try? SDFFile.writeCache(field, compiler: compiler, to: url)
        return field
    }
}
