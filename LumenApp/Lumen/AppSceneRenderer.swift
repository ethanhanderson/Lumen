import CoreGraphics
import Foundation
import ImageIO
import LumenComponents
import LumenControl
import LumenExport
import LumenStore
import UniformTypeIdentifiers

/// The offscreen renderer of the app for `scene.render` (`SceneRendering`): one frame of a scene as a PNG, drawn by the engine
/// through `LumenExport` in this process. It runs off the main thread and has a renderer of its own (I-APP-RUN-1), the same
/// one that `lumen` uses when the app is closed, so a render is the same picture with the app open or closed.
struct AppSceneRenderer: SceneRendering {
    /// A stored scene at `time` (nil: the scene's default time).
    func png(of scene: StoredScene, time: Double?, maxEdge: Int) async throws -> Data {
        try await png(document: scene.document, assetDirectory: scene.assetDirectory, time: time, maxEdge: maxEdge)
    }

    /// A picture of a whole page (`SceneRendering.png(ofPage:scenes:maxEdge:)`). `page.render` ALWAYS draws through this method
    /// (the app open or closed), so the picture is the same in both cases: each frame is rendered with `StillExporter` at the size it
    /// has in the picture, and drawn at its place on a neutral background, as `OfflineRenderer` does it for `lumen`.
    func png(ofPage page: PageSnapshot, scenes: [StoredScene], maxEdge: Int) async throws -> Data {
        guard let bounds = PagePicture.bounds(of: page), !page.frames.isEmpty else {
            throw ControlFailure(code: .invalid, message: "The page has no frame, so there is nothing to draw.", fix: "Create a scene in the category with scene.create, then run page.render again.")
        }
        let layout = PagePicture.layout(bounds: bounds, maxEdge: maxEdge)
        let byRef = Dictionary(scenes.map { ($0.summary.ref, $0) }, uniquingKeysWith: { first, _ in first })
        let context = try Self.context(width: layout.width, height: layout.height)
        for frame in page.frames {
            guard !Task.isCancelled else {
                throw ControlFailure(code: .unavailable, message: "cancelled", fix: "The request was cancelled before it ended. Run the command again.")
            }
            guard let scene = byRef[frame.ref] else {
                throw ControlFailure(code: .internalError, message: "The stored scene of the frame \(frame.ref) is missing.", fix: "Run the command again. If it fails again, report this message.")
            }
            let rect = layout.pixelRect(of: frame.rect)
            let image = try Self.decode(try await png(of: scene, time: nil, maxEdge: Int(max(rect.width, rect.height).rounded(.up))))
            Self.draw(image, at: rect, in: context)
        }
        return try Self.encode(context)
    }

    /// An opaque 8-bit sRGB bitmap with the neutral dark background of a page picture.
    private static func context(width: Int, height: Int) throws -> CGContext {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ControlFailure(code: .internalError, message: "The page picture of \(width)x\(height) pixels cannot be allocated.", fix: "Run the command again with a smaller `maxEdge`.")
        }
        context.setFillColor(CGColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        return context
    }

    /// Draws `image` into `rect` (picture pixels, `y` down), with a thin edge line so a dark frame is still visible.
    private static func draw(_ image: CGImage, at rect: FrameRect, in context: CGContext) {
        let target = CGRect(x: rect.x, y: Double(context.height) - rect.y - rect.height, width: rect.width, height: rect.height)
        context.draw(image, in: target)
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
        context.setLineWidth(1)
        context.stroke(target.insetBy(dx: 0.5, dy: 0.5))
    }

    private static func decode(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ControlFailure(code: .internalError, message: "The picture of a frame cannot be read back.", fix: "Run the command again. If it fails again, report this message.")
        }
        return image
    }

    private static func encode(_ context: CGContext) throws -> Data {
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

    /// One frame of `document`, 8-bit sRGB.
    /// - Ensures: the longer edge is `min(maxEdge, canvas long edge)`; the shorter edge keeps the aspect (at least 16).
    /// - Throws: `ControlFailure` only.
    func png(document: SceneDocument, assetDirectory: URL?, time: Double?, maxEdge: Int) async throws -> Data {
        let size = Self.size(of: document.canvas, maxEdge: maxEdge)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-app-render-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let json: Data
        do { json = try SceneStore.encoder().encode(document) } catch {
            throw ControlFailure(code: .internalError, message: "The scene cannot be written for the renderer: \(error.localizedDescription)", fix: "Run scene.get on the scene to check it, then report this message.")
        }
        let job = StillJob(
            scene: .json(json, assetDirectory: assetDirectory), output: url,
            width: size.width, height: size.height, time: time ?? document.defaultTime,
            format: .png8, color: .sRGB)
        do {
            _ = try await StillExporter.export(job)
            return try Data(contentsOf: url)
        } catch let error as ExportError {
            throw Self.failure(error)
        } catch {
            throw ControlFailure(code: .internalError, message: "The render could not read its file: \(error.localizedDescription)", fix: "Run the command again. If it fails again, report this message.")
        }
    }

    /// The canvas scaled so that its longer edge is `min(maxEdge, long edge)`.
    static func size(of canvas: CanvasSettings, maxEdge: Int) -> (width: Int, height: Int) {
        let long = max(canvas.width, canvas.height, 1)
        let scale = min(1, Double(maxEdge) / Double(long))
        return (max(16, Int((Double(canvas.width) * scale).rounded())), max(16, Int((Double(canvas.height) * scale).rounded())))
    }

    private static func failure(_ error: ExportError) -> ControlFailure {
        switch error {
        case .options:
            return ControlFailure(code: .badRequest, message: error.description, fix: "Change `time` or `maxEdge` to a value in range, then run the command again.")
        default:
            return ControlFailure(code: .internalError, message: "The render failed. \(error.description)", fix: "Run scene.get on the scene to check it, then run the command again. If it fails again, report this message.")
        }
    }
}
