import CoreGraphics
import Foundation
import ImageIO
import LumenComponents
import LumenControl
import LumenExport
import LumenStore
import UniformTypeIdentifiers

/// Renders a scene to a PNG with the engine, in this process, when the app is closed. Uses LumenExport.
struct OfflineRenderer: SceneRendering {
    init() {}

    /// Renders one frame through `StillExporter` to a temporary 8-bit sRGB PNG, reads it, and deletes the file.
    /// - Ensures: the longer edge is `min(maxEdge, canvas long edge)`; the shorter edge keeps the canvas aspect (at least 16).
    /// - Ensures: `time == nil` renders at `document.defaultTime`.
    /// - Throws: `ControlFailure` only: `.badRequest` for a time the exporter refuses, `.internalError` for a failed render.
    func png(of scene: StoredScene, time: Double?, maxEdge: Int) async throws -> Data {
        let size = Self.size(of: scene.document.canvas, maxEdge: maxEdge)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-render-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let job = StillJob(
            scene: .json(try Self.encode(scene.document), assetDirectory: scene.assetDirectory), output: url,
            width: size.width, height: size.height, time: time ?? scene.document.defaultTime,
            format: .png8, color: .sRGB)
        do {
            _ = try await StillExporter.export(job)
            return try Data(contentsOf: url)
        } catch let error as ExportError {
            throw Self.failure(error)
        } catch {
            throw ControlFailure(code: .internalError, message: "The offline render could not read its file: \(error.localizedDescription)", fix: "Run the command again. If it fails again, report this message.")
        }
    }

    /// A picture of a whole page, drawn with the engine directly (`PageRenderer`): one renderer for every frame, each frame in a
    /// texture of the size it has in the picture, and one compositor draw.
    /// - Ensures: as `SceneRendering.png(ofPage:scenes:maxEdge:)`. The picture shows the bounds of the page plus a margin
    ///   (`PagePicture`); its longer edge is `min(maxEdge, longer edge of the bounds)`, so no frame is drawn above its native size.
    /// - Ensures: a cancelled task stops before the next frame and throws `ControlFailure(.unavailable)`.
    /// - Ensures: the picture is 8-bit sRGB, as the picture of one scene is.
    func png(ofPage page: PageSnapshot, scenes: [StoredScene], maxEdge: Int) async throws -> Data {
        try PageRenderer.png(ofPage: page, scenes: scenes, maxEdge: maxEdge)
    }

    /// The pixel size of the render: the canvas scaled so that its longer edge is `min(maxEdge, long edge)`.
    static func size(of canvas: CanvasSettings, maxEdge: Int) -> (width: Int, height: Int) {
        let long = max(canvas.width, canvas.height, 1)
        let scale = min(1, Double(maxEdge) / Double(long))
        return (max(16, Int((Double(canvas.width) * scale).rounded())), max(16, Int((Double(canvas.height) * scale).rounded())))
    }

    private static func encode(_ document: SceneDocument) throws -> Data {
        do { return try SceneStore.encoder().encode(document) } catch {
            throw ControlFailure(code: .internalError, message: "The scene cannot be written for the renderer: \(error.localizedDescription)", fix: "Run scene.get on the scene to check it, then report this message.")
        }
    }

    private static func failure(_ error: ExportError) -> ControlFailure {
        switch error {
        case .options:
            return ControlFailure(code: .badRequest, message: error.description, fix: "Change `time` or `maxEdge` to a value in range, then run the command again.")
        case .scene:
            return ControlFailure(code: .internalError, message: "The offline render failed. \(error.description)", fix: "The scene needs files (images, shapes, fonts) that were not found. Make sure the library folder with its assets is reachable: set LUMEN_SEED_LIBRARIES to the folder that holds the library, or import the library from the Libraries folder of the store, then run the command again.")
        default:
            return ControlFailure(code: .internalError, message: "The offline render failed. \(error.description)", fix: "Run scene.get on the scene to check it, then run the command again. If it fails again, report this message.")
        }
    }
}
