import CoreGraphics
import CoreText
import Foundation

/// A filled silhouette from a vector file. The path is in source units (SVG user space,
/// PDF points, or font units scaled to points) with y down.
public struct VectorShape: @unchecked Sendable {
    /// Filled outline. Every sub-path is already merged into one nonzero-winding path.
    public var path: CGPath
    /// The box that the fit modes use. For SVG this is the `viewBox`.
    public var viewBox: CGRect
    /// The filled parts before the union, with their own fill rules and real curves. The exact
    /// path mask uses these, so no boolean operation can approximate a curve.
    var parts: [FilledPath] = []

    public init(path: CGPath, viewBox: CGRect) {
        self.path = path
        self.viewBox = viewBox
        self.parts = [FilledPath(path: path, evenOdd: false)]
    }

    init(path: CGPath, viewBox: CGRect, parts: [FilledPath]) {
        self.path = path
        self.viewBox = viewBox
        self.parts = parts.isEmpty ? [FilledPath(path: path, evenOdd: false)] : parts
    }
}

/// Circles, ellipses, and rounded corners as cubic Béziers of at most 45°. Core Graphics uses 90°
/// pieces (radial error about 2.7e-4 × r); 45° pieces keep it near 4e-6 × r, under 0.02 px even at a
/// 3000 px radius.
enum ExactArcs {
    static let maxStep = Double.pi / 4

    /// Append an elliptical arc (center, radii, start, sweep in radians; y down) to `path`.
    static func addArc(to path: CGMutablePath, center: CGPoint, rx: CGFloat, ry: CGFloat,
                       start: Double, sweep: Double, moveFirst: Bool) {
        let count = max(1, Int(ceil(abs(sweep) / maxStep)))
        let step = sweep / Double(count)
        let k = 4.0 / 3.0 * tan(step / 4)
        func point(_ a: Double) -> CGPoint { CGPoint(x: center.x + rx * CGFloat(cos(a)), y: center.y + ry * CGFloat(sin(a))) }
        func tangent(_ a: Double) -> CGPoint { CGPoint(x: -rx * CGFloat(sin(a)), y: ry * CGFloat(cos(a))) }
        if moveFirst { path.move(to: point(start)) } else { path.addLine(to: point(start)) }
        var a = start
        for _ in 0..<count {
            let b = a + step
            let pa = point(a), pb = point(b), ta = tangent(a), tb = tangent(b)
            path.addCurve(to: pb,
                          control1: CGPoint(x: pa.x + CGFloat(k) * ta.x, y: pa.y + CGFloat(k) * ta.y),
                          control2: CGPoint(x: pb.x - CGFloat(k) * tb.x, y: pb.y - CGFloat(k) * tb.y))
            a = b
        }
    }

    static func ellipse(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        addArc(to: path, center: CGPoint(x: rect.midX, y: rect.midY), rx: rect.width / 2, ry: rect.height / 2,
               start: 0, sweep: 2 * .pi, moveFirst: true)
        path.closeSubpath()
        return path
    }

    static func roundedRect(_ rect: CGRect, rx: CGFloat, ry: CGFloat) -> CGPath {
        let rx = min(rx, rect.width / 2), ry = min(ry, rect.height / 2)
        guard rx > 0, ry > 0 else { return CGPath(rect: rect, transform: nil) }
        let path = CGMutablePath()
        let half = Double.pi / 2
        addArc(to: path, center: CGPoint(x: rect.maxX - rx, y: rect.minY + ry), rx: rx, ry: ry, start: -half, sweep: half, moveFirst: true)
        addArc(to: path, center: CGPoint(x: rect.maxX - rx, y: rect.maxY - ry), rx: rx, ry: ry, start: 0, sweep: half, moveFirst: false)
        addArc(to: path, center: CGPoint(x: rect.minX + rx, y: rect.maxY - ry), rx: rx, ry: ry, start: half, sweep: half, moveFirst: false)
        addArc(to: path, center: CGPoint(x: rect.minX + rx, y: rect.minY + ry), rx: rx, ry: ry, start: 2 * half, sweep: half, moveFirst: false)
        path.closeSubpath()
        return path
    }
}

/// Where a vector shape comes from.
public enum VectorSource: Sendable {
    case svg(URL)
    case svgText(String)
    case pdf(URL, page: Int)
    case glyphs(String, fontName: String, size: CGFloat)

    public func load() throws -> VectorShape {
        switch self {
        case .svg(let url):
            let data = try Data(contentsOf: url)
            return try SVGParser.parse(data: data)
        case .svgText(let text):
            return try SVGParser.parse(data: Data(text.utf8))
        case .pdf(let url, let page):
            return try PDFPathExtractor.shape(url: url, page: page)
        case .glyphs(let text, let fontName, let size):
            return try GlyphPaths.shape(text: text, fontName: fontName, size: size)
        }
    }
}

public enum VectorError: Error, CustomStringConvertible, Equatable {
    case parse(String)
    case unsupported(String)
    case empty(String)
    case gpu(String)
    case file(String)

    public var description: String {
        switch self {
        case .parse(let message): return "Vector parse failed: \(message)"
        case .unsupported(let message): return "Vector feature is not supported: \(message)"
        case .empty(let message): return "Vector shape is empty: \(message)"
        case .gpu(let message): return "SDF compile failed: \(message)"
        case .file(let message): return "SDF file failed: \(message)"
        }
    }
}

/// One filled sub-shape before the union. `evenOdd` is the SVG / PDF fill rule.
struct FilledPath {
    var path: CGPath
    var evenOdd: Bool
}

enum PathUnion {
    /// Merge filled paths into one nonzero path with no interior edges (`07` §4.2).
    static func merge(_ paths: [FilledPath]) -> CGPath? {
        var result: CGPath?
        for item in paths where !item.path.isEmpty {
            let normalized = item.path.normalized(using: item.evenOdd ? .evenOdd : .winding)
            if let current = result {
                result = current.union(normalized, using: .winding)
            } else {
                result = normalized
            }
        }
        return result
    }
}

/// Text outlines from Core Text.
enum GlyphPaths {
    static func shape(text: String, fontName: String, size: CGFloat) throws -> VectorShape {
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let combined = CGMutablePath()
        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let runFont = attributes[kCTFontAttributeName as String].map { $0 as! CTFont } ?? font
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            for index in 0..<count {
                // Core Text is y up. Flip so the shape is y down like SVG.
                var transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: positions[index].x, ty: positions[index].y)
                if let glyph = CTFontCreatePathForGlyph(runFont, glyphs[index], &transform) {
                    combined.addPath(glyph)
                }
            }
        }
        guard !combined.isEmpty, let merged = PathUnion.merge([FilledPath(path: combined, evenOdd: false)]) else {
            throw VectorError.empty("text \"\(text)\" in \(fontName) has no outlines")
        }
        // Glyph outlines are already non-overlapping contours; keep the font's own curves.
        return VectorShape(path: merged, viewBox: merged.boundingBoxOfPath, parts: [FilledPath(path: combined, evenOdd: false)])
    }
}
