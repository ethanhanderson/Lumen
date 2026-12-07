import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
import LumenEngine

/// Owns the engine for one export. `ShaderRenderer` is not `Sendable`, so it lives inside this actor and is only
/// touched here; everything that leaves the actor is a `Sendable` value (a `CGImage` or a finished frame token).
actor FrameRenderer {
    nonisolated let device: MTLDevice
    private let renderer: ShaderRenderer
    private let transform: OutputTransform
    private let width: Int
    private let height: Int
    /// The work textures are this many times the output size on each side; the output transform averages them down.
    private let supersample: Int
    /// Opaque background for exports without alpha, in the engine's working space.
    nonisolated let background: SIMD4<Float>
    /// Ring of linear work textures: frame N+1 renders while the output transform of frame N still reads its own.
    private var work: [MTLTexture] = []
    private var cursor = 0

    /// - Requires: `supersample` is 1, 2, or 4; `width × supersample` and `height × supersample` are valid texture sizes.
    /// - Ensures: the work textures are `supersample ×` the output size; `edits` are applied to the loaded scene (I9);
    ///   with `appliesSceneToneMap` false the frames stay scene-referred, and the caller's encoding applies the curve.
    /// - `audio` is the analysis that drives `AudioSpectrum` layers (see I12); nil means silence.
    /// - Throws: `ExportError.scene` if the scene does not load or an edit names an unknown node; `render` otherwise.
    init(scene: LoadedScene, width: Int, height: Int, supersample: Int = 1, ringSize: Int = 3, edits: [SceneEdit] = [],
         appliesSceneToneMap: Bool = true, audio: AudioAnalysis? = nil) async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw ExportError.render("no Metal device")
        }
        self.device = device
        self.width = width
        self.height = height
        self.supersample = max(1, supersample)
        self.background = scene.backgroundColor
        do {
            renderer = try ShaderRenderer(device: device)
            transform = try OutputTransform(device: device)
            renderer.assetDirectory = scene.assetDirectory
            renderer.appliesSceneToneMap = appliesSceneToneMap
            try renderer.setScene(scene.document)
            renderer.setAudioAnalysis(audio)
            // Edits change the loaded scene only, never the scene file (I9).
            for edit in edits {
                try renderer.setParameter(edit.name, value: edit.value, nodeID: edit.nodeID)
            }
        } catch {
            throw ExportError.scene(String(describing: error))
        }
        work = try Self.workTextures(device: device, width: width * self.supersample, height: height * self.supersample,
                                     count: max(1, ringSize))
    }

    private static func workTextures(device: MTLDevice, width: Int, height: Int, count: Int) throws -> [MTLTexture] {
        try (0..<count).map { index in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                throw ExportError.render("cannot allocate the \(width)×\(height) work texture")
            }
            texture.label = "LumenExport.work.\(index)"
            return texture
        }
    }

    /// Encode the scene at `time` into `commandBuffer`, ending with the next work texture written. Nothing is committed
    /// or waited for here: the frame and its output transform share one buffer on the engine queue, so the queue orders
    /// the work textures and the engine's own textures between frames.
    /// - Throws: `ExportError.scene` if photos or fields are missing (I7). This is checked before the buffer is committed.
    private func encodeFrame(at time: Double, in commandBuffer: MTLCommandBuffer) throws -> MTLTexture {
        let target = work[cursor]
        cursor = (cursor + 1) % work.count
        do {
            renderer.setTime(time)
            try renderer.encode(to: target, in: commandBuffer)
        } catch {
            throw ExportError.render("frame at \(time) s: \(error)")
        }
        // The engine waits for photos and shape fields before the first frame; anything still missing is a broken
        // scene, and exporting it would write a file that looks fine and is not.
        if !renderer.mediaWarnings.isEmpty {
            throw ExportError.scene("missing media: " + renderer.mediaWarnings.joined(separator: "; "))
        }
        return target
    }

    /// One still frame, encoded by `encoding` and laid out as `layout` asks. Commits one command buffer and waits for it.
    /// - Ensures: the image is the output size, in the pixel layout and color space of `layout` (I4).
    func stillImage(at time: Double, encoding: OutputEncoding, layout: StillLayout) throws -> CGImage {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: layout.pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderWrite, .shaderRead]
        descriptor.storageMode = .shared
        guard let destination = device.makeTexture(descriptor: descriptor), let commandBuffer = renderer.commandQueue.makeCommandBuffer() else {
            throw ExportError.render("cannot allocate the output texture")
        }
        let source = try encodeFrame(at: time, in: commandBuffer)
        do {
            try transform.encode(source: source, destination: destination, encoding: encoding, supersample: supersample,
                                 commandBuffer: commandBuffer)
        } catch {
            throw ExportError.render(String(describing: error))
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw ExportError.render(error.localizedDescription) }
        return try layout.image(from: destination)
    }

    // MARK: Video frames

    /// A frame handed to the GPU. `wait()` returns when its pixels are final.
    struct Submitted: Sendable {
        fileprivate let fence: GPUFence
        func wait() async throws { try await fence.wait() }
    }

    /// A pixel buffer as a Metal texture. The cache texture must live until the GPU finishes with it.
    private struct WrappedTexture: @unchecked Sendable { // I6
        let texture: MTLTexture
        let cvTexture: CVMetalTexture
    }

    private var textureCache: CVMetalTextureCache?

    /// Encode the scene at `time` and the color-managed write into `buffer` in one command buffer. Returns once it is
    /// committed, not when it has finished, so the CPU encodes the next frame while the GPU renders this one.
    /// The buffer's color tags are set here; the pixels are final when `wait()` returns.
    func submit(time: Double, frameIndex: Int, into buffer: CVReadOnlyPixelBuffer, format: MTLPixelFormat,
                encoding: OutputEncoding) throws -> Submitted {
        if textureCache == nil {
            CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        }
        guard let cache = textureCache else { throw ExportError.encode("cannot create the Metal texture cache") }
        let wrapped: WrappedTexture? = buffer.withUnsafeBuffer { pixelBuffer in
            var cvTexture: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixelBuffer,
                [kCVMetalTextureUsage as String: MTLTextureUsage([.shaderWrite, .shaderRead]).rawValue] as CFDictionary,
                format, CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer), 0, &cvTexture)
            guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
            return WrappedTexture(texture: texture, cvTexture: cvTexture)
        }
        guard let wrapped, let commandBuffer = renderer.commandQueue.makeCommandBuffer() else {
            throw ExportError.encode("cannot wrap the pixel buffer as a Metal texture")
        }
        let target = wrapped.texture
        commandBuffer.label = "LumenExport.frame.\(frameIndex)"
        let source = try encodeFrame(at: time, in: commandBuffer)
        do {
            try transform.encode(source: source, destination: target, encoding: encoding, supersample: supersample,
                                 frameIndex: frameIndex, commandBuffer: commandBuffer)
        } catch {
            throw ExportError.render(String(describing: error))
        }
        let fence = GPUFence()
        // Registered before commit (Metal requires it). The handler keeps the CVMetalTexture alive until the GPU is done.
        commandBuffer.addCompletedHandler { finished in
            _ = wrapped // keeps the CVMetalTexture (and its pixel buffer) alive
            fence.signal(error: finished.error)
        }
        commandBuffer.commit()
        return Submitted(fence: fence)
    }
}
