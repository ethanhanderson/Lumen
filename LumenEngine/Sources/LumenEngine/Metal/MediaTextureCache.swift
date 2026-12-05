import Foundation
import Metal

/// GPU textures for scene media (photos, text and banner-mask rasters, shape fields), shared by
/// every renderer on one device (`MetalContext.mediaTextures`).
///
/// A texture is never written after it is stored, so two renderers can read it at once. All
/// renderers on a device share one command queue, so an upload committed by one renderer runs
/// before any later frame that reads it, from any renderer.
///
/// A new renderer for a scene (a scene switch, a preview job) finds the photos, mip chains and
/// rasters that an earlier renderer made, and does not decode, upload or raster them again.
///
/// Keys: the caller's identity for one exact texture. Families: one key for the newest texture
/// of a source at any size (a photo url, a text spec), so a live frame can show it while the
/// texture for a new size is made.
final class MediaTextureCache: @unchecked Sendable {
    /// Least recently used textures go first when the total passes this size.
    private let byteLimit: Int
    private let lock = NSLock()
    private var textures: [String: (texture: MTLTexture, bytes: Int)] = [:]
    private var order: [String] = []
    private var totalBytes = 0
    private var newestInFamily: [String: String] = [:]

    init(byteLimit: Int = 1024 * 1024 * 1024) {
        self.byteLimit = byteLimit
    }

    func texture(_ key: String) -> MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = textures[key] else { return nil }
        touch(key)
        return entry.texture
    }

    /// The newest texture stored for `family`, at any size.
    func newest(family: String) -> MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        guard let key = newestInFamily[family] else { return nil }
        return textures[key]?.texture
    }

    func store(_ texture: MTLTexture, key: String, family: String? = nil) {
        let bytes = Self.byteSize(of: texture)
        lock.lock()
        defer { lock.unlock() }
        if let old = textures[key] {
            totalBytes -= old.bytes
        }
        textures[key] = (texture, bytes)
        totalBytes += bytes
        touch(key)
        if let family {
            newestInFamily[family] = key
        }
        while totalBytes > byteLimit, let oldest = order.first, oldest != key {
            order.removeFirst()
            if let removed = textures.removeValue(forKey: oldest) {
                totalBytes -= removed.bytes
            }
        }
    }

    /// Call with `lock` held.
    private func touch(_ key: String) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        order.append(key)
    }

    /// Approximate: pixels times bytes per pixel, plus a third for a mip chain.
    private static func byteSize(of texture: MTLTexture) -> Int {
        let bytesPerPixel: Int
        switch texture.pixelFormat {
        case .r32Float, .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb: bytesPerPixel = 4
        case .rgba16Float: bytesPerPixel = 8
        case .rgba32Float: bytesPerPixel = 16
        default: bytesPerPixel = 4
        }
        let base = texture.width * texture.height * bytesPerPixel
        return texture.mipmapLevelCount > 1 ? base + base / 3 : base
    }
}
