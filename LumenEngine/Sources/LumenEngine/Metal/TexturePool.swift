import Metal

/// RTT and media textures.
///
/// Render targets are bound to a key only while a frame needs them. The executor releases a key after the
/// last step that reads or writes it, and the texture goes to a free list; the next target of the same size,
/// format and usage reuses it. A frame then needs about as many full-size textures as the graph is wide, not
/// one for every node. Keys in `pinned` (cached results such as the paper field) keep their texture. A resize
/// destroys the free list and the bound targets.
final class TexturePool {
    private let context: MetalContext
    private var renderTargets: [String: MTLTexture] = [:]
    private var freeTargets: [MTLTexture] = []
    /// Keys that keep their texture across frames (their draw is cached).
    var pinned: Set<String> = []
    /// Keys whose render target carries a mip chain (set per frame by the executor). Only keys whose every reader
    /// samples them through `mippedCopy` or `mipLevelView` qualify, so no other pass ever samples the chain.
    var mipKeys: Set<String> = []
    /// The textures `renderTarget` made with a mip chain. `mippedCopy` generates a chain in place only for these.
    private var chainTargets: Set<ObjectIdentifier> = []
    /// Most render targets that existed at once, since the last `resetStats`.
    private(set) var peakTargets = 0
    private(set) var createdTargets = 0
    private var media: [String: MTLTexture] = [:]
    private var computeTargets: [String: MTLTexture] = [:]
    private var readback: MTLTexture?
    private(set) var width = 1
    private(set) var height = 1

    init(context: MetalContext) {
        self.context = context
    }

    func beginFrame(width: Int, height: Int) {
        if width != self.width || height != self.height {
            renderTargets.removeAll()
            freeTargets.removeAll()
        chainTargets.removeAll()
            mipped.removeAll()
            levelViews.removeAll()
        }
        self.width = width
        self.height = height
    }

    /// Drops every render target, compute target and mip copy. The media textures stay.
    func releaseTargets() {
        renderTargets.removeAll()
        freeTargets.removeAll()
        chainTargets.removeAll()
        mipped.removeAll()
        levelViews.removeAll()
        computeTargets.removeAll()
    }

    func reset() {
        renderTargets.removeAll()
        freeTargets.removeAll()
        chainTargets.removeAll()
        mipped.removeAll()
        levelViews.removeAll()
        media.removeAll()
        computeTargets.removeAll()
    }

    var textureCount: Int { renderTargets.count + freeTargets.count + media.count + computeTargets.count }

    /// Full-size render targets that exist: bound to a key or waiting on the free list.
    var renderTargetCount: Int { renderTargets.count + freeTargets.count }

    func resetStats() {
        peakTargets = renderTargetCount
        createdTargets = 0
    }

    /// Returns every bound key that the frame does not use (left from an earlier scene or frame) to the free list.
    func releaseUnused(keeping used: Set<String>) {
        for key in renderTargets.keys where !used.contains(key) && !pinned.contains(key) { release(key: key) }
    }

    /// Returns the key's texture to the free list. A pinned key keeps it.
    func release(key: String) {
        guard !pinned.contains(key), let texture = renderTargets.removeValue(forKey: key) else { return }
        freeTargets.append(texture)
    }

    /// A storage texture at a fixed compute resolution (blur kit). It does not follow the canvas size.
    func computeTarget(key: String, width: Int, height: Int, format: MTLPixelFormat? = nil) throws -> MTLTexture {
        let format = format ?? context.rttPixelFormat
        if let existing = computeTargets[key], existing.width == width, existing.height == height,
           existing.pixelFormat == format {
            return existing
        }
        let texture = try makeTexture(
            width: width,
            height: height,
            format: format,
            usage: [.shaderRead, .shaderWrite],
            label: key
        )
        computeTargets[key] = texture
        return texture
    }

    func renderTarget(key: String, shaderWrite: Bool = false) throws -> MTLTexture {
        // A compute-written target never carries a chain (generateMipmaps needs a render target).
        let withMips = !shaderWrite && mipKeys.contains(key)
        if let existing = renderTargets[key],
           existing.width == width,
           existing.height == height,
           (existing.mipmapLevelCount > 1) == withMips {
            if !shaderWrite || existing.usage.contains(.shaderWrite) {
                return existing
            }
        }
        let usage: MTLTextureUsage = shaderWrite ? [.shaderRead, .shaderWrite] : [.renderTarget, .shaderRead]
        if let existing = renderTargets[key] {
            // Same key, wrong usage, size or mip chain: replace it.
            renderTargets[key] = nil
            freeTargets.append(existing)
        }
        let texture: MTLTexture
        if let index = freeTargets.firstIndex(where: {
            $0.width == width && $0.height == height && $0.usage == usage && ($0.mipmapLevelCount > 1) == withMips
        }) {
            texture = freeTargets.remove(at: index)
        } else {
            texture = try makeTexture(
                width: width, height: height, format: context.rttPixelFormat, usage: usage, label: key, mipmapped: withMips)
            if withMips { chainTargets.insert(ObjectIdentifier(texture)) }
            createdTargets += 1
        }
        renderTargets[key] = texture
        peakTargets = max(peakTargets, renderTargetCount)
        return texture
    }

    private var mipped: [String: MTLTexture] = [:]

    private struct LevelViewKey: Hashable {
        var texture: ObjectIdentifier
        var level: Int
    }

    private var levelViews: [LevelViewKey: MTLTexture] = [:]

    /// Level `level` of a mip chain as a texture of its own size (a view of the same storage, no copy), so a
    /// compute pass reads it with `read(gid)` like a plain texture.
    func mipLevelView(of mip: MTLTexture, level: Int) throws -> MTLTexture {
        let key = LevelViewKey(texture: ObjectIdentifier(mip), level: level)
        if let view = levelViews[key] { return view }
        guard let view = mip.makeTextureView(
            pixelFormat: mip.pixelFormat, textureType: .type2D, levels: level..<(level + 1), slices: 0..<1) else {
            throw LumenEngineError.commandBuffer("Mip level view \(level) was not created.")
        }
        view.label = "\(mip.label ?? "mip").level\(level)"
        levelViews[key] = view
        return view
    }

    /// A mip-chained version of `source` (the lens samples its input at a level that matches its tap spacing,
    /// so a long fan needs few taps). Encodes the chain on `commandBuffer`. When `source` is a render target that
    /// the pool made with a chain (`mipKeys`), the chain is generated in place and `source` is returned: no copy.
    /// Otherwise level 0 is copied into a texture shared by every caller of the same size and format: each consumer
    /// encodes right after its copy, and the passes are ordered by hazard tracking, so a copy never overwrites a mip
    /// that an earlier pass still reads. `key` only labels the texture.
    func mippedCopy(of source: MTLTexture, key: String, commandBuffer: MTLCommandBuffer) throws -> MTLTexture {
        if chainTargets.contains(ObjectIdentifier(source)) {
            guard let blit = commandBuffer.makeBlitCommandEncoder() else {
                throw LumenEngineError.commandBuffer("Mip blit encoder was not created.")
            }
            blit.generateMipmaps(for: source)
            blit.endEncoding()
            return source
        }
        // One texture per size, format and kind of caller (draw passes or the frost), so a frost never shares a
        // chain with a lens that reads it in another encoder.
        let kind = key.hasPrefix("mip:") ? "draw" : "frost"
        let shared = "\(source.width)x\(source.height)|\(source.pixelFormat.rawValue)|\(kind)"
        var texture = mipped[shared]
        if texture == nil {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: source.pixelFormat, width: source.width, height: source.height, mipmapped: true)
            descriptor.usage = [.shaderRead, .renderTarget]
            descriptor.storageMode = .private
            guard let made = context.device.makeTexture(descriptor: descriptor) else {
                throw LumenEngineError.commandBuffer("Texture \(key) was not created.")
            }
            made.label = "mip.\(shared)"
            mipped[shared] = made
            texture = made
        }
        guard let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw LumenEngineError.commandBuffer("Mip blit encoder was not created.")
        }
        blit.copy(from: source, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: source.width, height: source.height, depth: 1),
                  to: texture!, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.generateMipmaps(for: texture!)
        blit.endEncoding()
        return texture!
    }

    func computeTexture(key: String) -> MTLTexture? {
        computeTargets[key]
    }

    func mediaTexture(key: String) -> MTLTexture? {
        media[key]
    }

    func storeMedia(_ texture: MTLTexture, key: String) {
        media[key] = texture
    }

    func makeUploadTexture(width: Int, height: Int, label: String) throws -> MTLTexture {
        try makeTexture(
            width: width,
            height: height,
            format: .rgba8Unorm,
            usage: [.shaderRead],
            label: label,
            storage: .shared
        )
    }

    func makeDataTexture(width: Int, height: Int, format: MTLPixelFormat, label: String) throws -> MTLTexture {
        try makeTexture(
            width: width,
            height: height,
            format: format,
            usage: [.shaderRead],
            label: label,
            storage: .shared
        )
    }

    func makeReadbackTexture(matching source: MTLTexture) throws -> MTLTexture {
        if let readback,
           readback.width == source.width,
           readback.height == source.height,
           readback.pixelFormat == source.pixelFormat {
            return readback
        }
        let texture = try makeTexture(
            width: source.width,
            height: source.height,
            format: source.pixelFormat,
            usage: [.shaderRead],
            label: "readback",
            storage: .shared
        )
        readback = texture
        return texture
    }

    private func makeTexture(
        width: Int,
        height: Int,
        format: MTLPixelFormat,
        usage: MTLTextureUsage,
        label: String,
        storage: MTLStorageMode = .private,
        mipmapped: Bool = false
    ) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: max(width, 1),
            height: max(height, 1),
            mipmapped: mipmapped
        )
        descriptor.usage = usage
        descriptor.storageMode = storage
        guard let texture = context.device.makeTexture(descriptor: descriptor) else {
            throw LumenEngineError.commandBuffer("Texture \(label) was not created.")
        }
        texture.label = label
        return texture
    }
}
