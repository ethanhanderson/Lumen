import CoreGraphics
import Foundation
import ImageIO
import LumenComponents
import LumenControl
import LumenEngine
import LumenStore
import Metal
import UniformTypeIdentifiers
import simd

/// The picture of a page, drawn with the engine in this process: one `ShaderRenderer` renders each frame into a texture of the
/// size that the frame has in the picture, and one `CanvasCompositor.draw` puts every frame at its place.
enum PageRenderer {
    /// The neutral dark background of a page picture, as an sRGB value.
    private static let background: (red: Float, green: Float, blue: Float) = (0.11, 0.11, 0.12)

    /// - Requires: `scenes` holds the stored scene of each frame of `page`.
    /// - Ensures: the longer edge of the picture is `min(maxEdge, longer edge of the bounds)` (`PagePicture.layout`); each frame is
    ///   rendered at the size it has in the picture, never above its native size, at the default time of its scene, and drawn at
    ///   its place with a thin edge line. The result is an 8-bit sRGB PNG: the picture is Display P3 on the GPU and is converted.
    /// - Ensures: a cancelled task stops before the next frame and throws `ControlFailure(.unavailable)`.
    /// - Throws: `ControlFailure` only.
    static func png(ofPage page: PageSnapshot, scenes: [StoredScene], maxEdge: Int) throws -> Data {
        guard let bounds = PagePicture.bounds(of: page), !page.frames.isEmpty else {
            throw ControlFailure(code: .invalid, message: "The page has no frame, so there is nothing to draw.", fix: "Create a scene in the category with scene.create, then run page.render again.")
        }
        let layout = PagePicture.layout(bounds: bounds, maxEdge: maxEdge)
        do {
            let compositor = try CanvasCompositor()
            let quads = try frameQuads(of: page, scenes: scenes, layout: layout, compositor: compositor)
            let target = try pictureTexture(width: layout.width, height: layout.height)
            let linear = SIMD4<Float>(linearValue(background.red), linearValue(background.green), linearValue(background.blue), 1)
            try compositor.draw(quads, background: linear, to: .texture(target))
            return try encodePNG(readBack(target))
        } catch let error as ControlFailure {
            throw error
        } catch let error as LumenEngineError {
            throw ControlFailure(
                code: .internalError, message: "The page render failed. \(error.description)",
                fix: "A scene may need files (images, shapes, fonts) that were not found. Set LUMEN_SEED_LIBRARIES to the folder that holds the library, or import the library from the Libraries folder of the store, then run the command again.")
        } catch {
            throw ControlFailure(code: .internalError, message: "The page render failed: \(error.localizedDescription)", fix: "Run the command again. If it fails again, report this message.")
        }
    }

    /// Renders each frame with the one renderer into its own texture and returns the quads, back to front (frame order).
    private static func frameQuads(of page: PageSnapshot, scenes: [StoredScene], layout: PagePicture.Layout, compositor: CanvasCompositor) throws -> [CompositeQuad] {
        let byRef = Dictionary(scenes.map { ($0.summary.ref, $0) }, uniquingKeysWith: { first, _ in first })
        let renderer = try ShaderRenderer()
        renderer.waitsForMedia = true
        var quads: [CompositeQuad] = []
        for frame in page.frames {
            try checkCancelled()
            guard let scene = byRef[frame.ref] else {
                throw ControlFailure(code: .internalError, message: "The stored scene of the frame \(frame.ref) is missing.", fix: "Run the command again. If it fails again, report this message.")
            }
            let place = snapped(layout.pixelRect(of: frame.rect))
            let texture = try compositor.makeFrameTexture(width: place.width, height: place.height, mipmapped: false)
            try render(scene, size: place, into: texture, with: renderer)
            quads.append(CompositeQuad(
                texture: texture, rect: CGRect(x: place.x, y: place.y, width: place.width, height: place.height),
                outlineWidth: 1, outlineColor: SIMD4<Float>(1, 1, 1, 0.18)))
        }
        return quads
    }

    private static func render(_ scene: StoredScene, size: Place, into texture: any MTLTexture, with renderer: ShaderRenderer) throws {
        let json: Data
        do { json = try SceneStore.encoder().encode(scene.document) } catch {
            throw ControlFailure(code: .internalError, message: "The scene cannot be written for the renderer: \(error.localizedDescription)", fix: "Run scene.get on the scene to check it, then report this message.")
        }
        renderer.assetDirectory = scene.assetDirectory
        try renderer.setScene(json: json)
        renderer.setRenderSize(RenderSize(width: size.width, height: size.height))
        renderer.setTime(scene.document.defaultTime)
        try renderer.render(to: .texture(texture))
    }

    /// A frame rectangle in whole picture pixels, so a texture of its size is copied one to one.
    private struct Place {
        var x: Int
        var y: Int
        var width: Int
        var height: Int
    }

    private static func snapped(_ rect: FrameRect) -> Place {
        Place(x: Int(rect.x.rounded()), y: Int(rect.y.rounded()), width: max(1, Int(rect.width.rounded())), height: max(1, Int(rect.height.rounded())))
    }

    private static func checkCancelled() throws {
        guard !Task.isCancelled else {
            throw ControlFailure(code: .unavailable, message: "cancelled", fix: "The request was cancelled before it ended. Run the command again.")
        }
    }

    // MARK: Picture

    private static func pictureTexture(width: Int, height: Int) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let device = MTLCreateSystemDefaultDevice(), let texture = device.makeTexture(descriptor: descriptor) else {
            throw ControlFailure(code: .internalError, message: "The page picture of \(width)x\(height) pixels cannot be allocated.", fix: "Run the command again with a smaller `maxEdge`.")
        }
        return texture
    }

    private static func linearValue(_ encoded: Float) -> Float {
        encoded <= 0.04045 ? encoded / 12.92 : powf((encoded + 0.055) / 1.055, 2.4)
    }

    /// The picture as a Display P3 image (the compositor writes sRGB-encoded Display P3), drawn into an sRGB bitmap.
    private static func readBack(_ texture: any MTLTexture) throws -> CGContext {
        let bytesPerRow = texture.width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * texture.height)
        texture.getBytes(&bytes, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3), let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: p3,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let context = CGContext(data: nil, width: texture.width, height: texture.height, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ControlFailure(code: .internalError, message: "The page picture cannot be read back.", fix: "Run the command again. If it fails again, report this message.")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: texture.width, height: texture.height))
        return context
    }

    private static func encodePNG(_ context: CGContext) throws -> Data {
        let output = NSMutableData()
        guard let image = context.makeImage(), let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw ControlFailure(code: .internalError, message: "The page picture cannot be written as PNG.", fix: "Run the command again. If it fails again, report this message.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ControlFailure(code: .internalError, message: "The page picture cannot be written as PNG.", fix: "Run the command again. If it fails again, report this message.")
        }
        return output as Data
    }
}
