import Metal
import Synchronization

/// Photo and raster uploads that run off the render thread. A live frame never waits for Core Text, Core Graphics,
/// or a photo decode: it starts the job here and shows the texture once the shared media cache has it.
/// `Sendable`: its own state is behind a `Mutex`, and it uses only the device-wide `MetalContext`. See I-REN-6.
final class MediaUploads: Sendable {
    private let context: MetalContext
    /// Keys of jobs in flight: `image|<token>` for photos, `raster|<identity>` for rasters.
    private let inFlight = Mutex<Set<String>>([])
    /// Concurrent: the photos of a live scene decode at the same time (five photos took five decode times in a row
    /// on a serial queue). `inFlight` still allows one job for each key.
    private static let queue = DispatchQueue(label: "LumenEngine.imageUpload", qos: .userInitiated, attributes: .concurrent)

    init(context: MetalContext) {
        self.context = context
    }

    /// Starts `work` on the upload queue unless a job with `key` is already in flight.
    /// - Ensures: at most one job for each `key` runs at a time; `key` is free again when `work` returns.
    /// - Returns: false, and runs nothing, if a job with `key` is in flight.
    @discardableResult
    func start(_ key: String, _ work: @escaping @Sendable (MediaUploads) -> Void) -> Bool {
        guard inFlight.withLock({ $0.insert(key).inserted }) else { return false }
        Self.queue.async {
            work(self)
            self.inFlight.withLock { _ = $0.remove(key) }
        }
        return true
    }

    /// RGBA8 bytes as a shared texture.
    /// - Requires: `bytes.count == width * height * 4`.
    /// - Ensures: the texture holds `bytes`; it is not stored in any cache.
    func uploadBytes(_ bytes: [UInt8], width: Int, height: Int, label: String) throws -> MTLTexture {
        precondition(bytes.count == width * height * 4, "upload size does not match \(width)×\(height) RGBA8")
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: max(width, 1), height: max(height, 1), mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = context.device.makeTexture(descriptor: descriptor) else {
            throw LumenEngineError.commandBuffer("Texture \(label) was not created.")
        }
        texture.label = label
        bytes.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: width * 4)
        }
        return texture
    }

    /// A photo with a full mip chain, so heavy downscales average instead of aliasing.
    /// - Ensures: a private `rgba8Unorm` texture with mipmaps; the blit is committed, not waited for, because the queue
    ///   orders it before any later pass that reads the texture. On a blit setup failure, returns the staging texture.
    func uploadMipped(_ bytes: [UInt8], width: Int, height: Int, label: String) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: max(width, 1), height: max(height, 1), mipmapped: true)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .private
        let staging = try uploadBytes(bytes, width: width, height: height, label: label + ":staging")
        guard let texture = context.device.makeTexture(descriptor: descriptor),
              let commandBuffer = context.commandQueue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            return staging
        }
        texture.label = label
        blit.copy(from: staging, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1), to: texture, destinationSlice: 0,
                  destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        commandBuffer.commit()
        return texture
    }
}
