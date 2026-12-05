import CoreGraphics
import Foundation
import LumenEngine

/// Where a scene canvas sits in the editor: the scene's aspect, fitted inside the area with a margin.
/// The canvas stage and `AppModel.canvasPixelSize(for:)` both use it, so a warm-up draws at the canvas's exact size.
enum CanvasFit {
    static let margin: CGFloat = 48

    static func size(canvas: CGSize, in container: CGSize) -> CGSize {
        guard canvas.width > 0, canvas.height > 0 else { return CGSize(width: 320, height: 180) }
        let available = CGSize(width: max(container.width - margin, 80), height: max(container.height - margin, 80))
        let fit = min(available.width / canvas.width, available.height / canvas.height)
        let scale = max(fit, 0.02)
        return CGSize(width: canvas.width * scale, height: canvas.height * scale)
    }

    /// The canvas size in pixels, rounded the same way as `CanvasMTKView.targetDrawableSize`.
    static func pixelSize(canvas: CGSize, in container: CGSize, scale: CGFloat) -> LumenEngine.RenderSize {
        let points = size(canvas: canvas, in: container)
        return LumenEngine.RenderSize(
            width: max(Int((points.width * scale).rounded()), 1),
            height: max(Int((points.height * scale).rounded()), 1)
        )
    }
}

