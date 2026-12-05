import CoreGraphics
import Foundation

/// The banner mask raster of the web app (`shape-mask.ts` paintBannerMask + `shape-fit.ts`):
/// the shape's own paths, filled white, placed by the ink rule, drawn at 2x and box-filtered down.
/// The raster is the mask's alpha. Pixel size equals the canvas, so edges stay sharp at any export size.
enum BannerMask {
    private static let rasterLimit = 8192

    /// Ink box: the union of the fill-geometry boxes of the shape's paths (SVG `getBBox`).
    static func inkBox(of shape: VectorShape) -> CGRect {
        var box = CGRect.null
        for part in shape.parts { box = box.union(part.path.boundingBoxOfPath) }
        return box
    }

    /// RGBA8 pixels, row 0 on top. White with the mask coverage in alpha.
    static func raster(markup: String, grow: Double, rotation: Double, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0,
              let data = markup.data(using: .utf8),
              let shape = try? SVGParser.parse(data: data), !shape.parts.isEmpty else { return nil }
        let ink = inkBox(of: shape)
        guard !ink.isNull, ink.width > 0, ink.height > 0 else { return nil }
        let unit = Double(shape.viewBox.width > 0 ? shape.viewBox.width : 500)

        let w = Double(width), h = Double(height)
        let size = max(w, h) * grow
        let longest = Double(max(ink.width, ink.height))
        // draw = scale * canvasH, with scale = maskPixelWidth / (ink.w / viewBox * canvasH).
        let draw = unit * size / longest
        let shiftX = ((Double(ink.midX) - Double(shape.viewBox.minX)) / unit - 0.5) * draw
        let shiftY = ((Double(ink.midY) - Double(shape.viewBox.minY)) / unit - 0.5) * draw
        let cx = w / 2 - shiftX, cy = h / 2 - shiftY

        let sample = (width * 2 <= rasterLimit && height * 2 <= rasterLimit) ? 2 : 1
        let sw = width * sample, sh = height * sample
        var big = [UInt8](repeating: 0, count: sw * sh)
        guard let space = CGColorSpace(name: CGColorSpace.linearGray),
              let ctx = CGContext(data: &big, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw,
                                  space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        // y-down canvas space, like the web 2D context.
        ctx.translateBy(x: 0, y: CGFloat(sh))
        ctx.scaleBy(x: 1, y: -1)
        ctx.scaleBy(x: CGFloat(sample), y: CGFloat(sample))
        ctx.translateBy(x: CGFloat(cx), y: CGFloat(cy))
        ctx.rotate(by: CGFloat(rotation * Double.pi / 180))
        ctx.translateBy(x: CGFloat(-draw / 2), y: CGFloat(-draw / 2))
        ctx.scaleBy(x: CGFloat(draw / unit), y: CGFloat(draw / unit))
        ctx.translateBy(x: -shape.viewBox.minX, y: -shape.viewBox.minY)
        ctx.setFillColor(gray: 1, alpha: 1)
        for part in shape.parts {
            ctx.addPath(part.path)
            ctx.fillPath(using: part.evenOdd ? .evenOdd : .winding)
        }

        return coverage(big, sampledWidth: sw, width: width, height: height, sample: sample)
    }

    /// Box-average `sample` x `sample` blocks of the supersampled raster into the alpha byte of an
    /// RGBA buffer (color 255). This runs on every canvas pixel, so it is optimized even in a Debug
    /// build (`@_optimize(speed)`): unoptimized, the loop took seconds at canvas size.
    @_optimize(speed)
    private static func coverage(_ big: [UInt8], sampledWidth sw: Int, width: Int, height: Int, sample: Int) -> [UInt8] {
        var out = [UInt8](repeating: 255, count: width * height * 4)
        let area = sample * sample
        big.withUnsafeBufferPointer { source in
            out.withUnsafeMutableBufferPointer { destination in
                for y in 0..<height {
                    for x in 0..<width {
                        var sum = 0
                        for dy in 0..<sample { for dx in 0..<sample { sum += Int(source[(y * sample + dy) * sw + x * sample + dx]) } }
                        destination[(y * width + x) * 4 + 3] = UInt8((sum + area / 2) / area)
                    }
                }
            }
        }
        return out
    }
}
