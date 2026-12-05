import CoreGraphics
import Foundation

/// Recovers a vector outline from an SDF (zero contour), so `.bin` files with no SVG source
/// can become editable SVG again (`07` §6). Output is polygons; a person checks the result.
public enum ContourTracer {
    /// Trace the zero contour. `distances` is row-major, row 0 at the top, field units.
    /// `tolerance` is the Douglas–Peucker error in texels.
    public static func trace(distances: [Float], size: Int, tolerance: Double = 0.25) -> CGPath {
        var edges: [Edge: Edge] = [:]   // marching-squares segments, keyed by start
        func value(_ x: Int, _ y: Int) -> Float { distances[y * size + x] }
        func cross(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> CGPoint {
            let a = value(x0, y0), b = value(x1, y1)
            let t = a == b ? 0.5 : CGFloat(a / (a - b))
            // Texel centers at (i + 0.5) / size.
            return CGPoint(x: (CGFloat(x0) + t * CGFloat(x1 - x0) + 0.5) / CGFloat(size),
                           y: (CGFloat(y0) + t * CGFloat(y1 - y0) + 0.5) / CGFloat(size))
        }
        for y in 0..<(size - 1) {
            for x in 0..<(size - 1) {
                // Corners: 0 top-left, 1 top-right, 2 bottom-right, 3 bottom-left. Bit set = inside.
                var code = 0
                if value(x, y) < 0 { code |= 1 }
                if value(x + 1, y) < 0 { code |= 2 }
                if value(x + 1, y + 1) < 0 { code |= 4 }
                if value(x, y + 1) < 0 { code |= 8 }
                if code == 0 || code == 15 { continue }
                let top = Edge(x: x, y: y, side: 0), right = Edge(x: x, y: y, side: 1)
                let bottom = Edge(x: x, y: y, side: 2), left = Edge(x: x, y: y, side: 3)
                // Each pair walks with the inside on the right (consistent orientation).
                let pairs: [(Edge, Edge)]
                switch code {
                case 1: pairs = [(left, top)]
                case 2: pairs = [(top, right)]
                case 3: pairs = [(left, right)]
                case 4: pairs = [(right, bottom)]
                case 5: pairs = [(left, top), (right, bottom)]
                case 6: pairs = [(top, bottom)]
                case 7: pairs = [(left, bottom)]
                case 8: pairs = [(bottom, left)]
                case 9: pairs = [(bottom, top)]
                case 10: pairs = [(top, right), (bottom, left)]
                case 11: pairs = [(bottom, right)]
                case 12: pairs = [(right, left)]
                case 13: pairs = [(right, top)]
                case 14: pairs = [(top, left)]
                default: pairs = []
                }
                for (a, b) in pairs { edges[a.canonical] = b.canonical }
            }
        }
        func point(_ e: Edge) -> CGPoint {
            switch e.side {
            case 0: return cross(e.x, e.y, e.x + 1, e.y)
            case 1: return cross(e.x + 1, e.y, e.x + 1, e.y + 1)
            case 2: return cross(e.x, e.y + 1, e.x + 1, e.y + 1)
            default: return cross(e.x, e.y, e.x, e.y + 1)
            }
        }
        let path = CGMutablePath()
        while let (start, _) = edges.first {
            var ring: [CGPoint] = []
            var current = start
            while let next = edges.removeValue(forKey: current) {
                ring.append(point(current))
                current = next
                if current == start { break }
            }
            guard ring.count >= 3 else { continue }
            let simplified = simplify(ring, tolerance: CGFloat(tolerance) / CGFloat(size))
            guard simplified.count >= 3 else { continue }
            path.addLines(between: simplified)
            path.closeSubpath()
        }
        return path
    }

    /// SVG text for a traced path in a `0 0 500 500` viewBox that matches the web `.bin` fit.
    public static func svg(from path: CGPath) -> String {
        // Field UV → viewBox units: the viewBox fills the middle 90 % of the field.
        var t = CGAffineTransform(translationX: -0.05, y: -0.05).concatenating(CGAffineTransform(scaleX: 500 / 0.9, y: 500 / 0.9))
        let placed = path.copy(using: &t) ?? path
        var d = ""
        placed.applyWithBlock { pointer in
            let e = pointer.pointee
            func f(_ p: CGPoint) -> String { String(format: "%.2f,%.2f", p.x, p.y) }
            switch e.type {
            case .moveToPoint: d += "M\(f(e.points[0]))"
            case .addLineToPoint: d += "L\(f(e.points[0]))"
            case .closeSubpath: d += "Z"
            default: break
            }
        }
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 500 500\">\n  <path d=\"\(d)\"/>\n</svg>\n"
    }

    private struct Edge: Hashable {
        var x: Int
        var y: Int
        var side: Int   // 0 top, 1 right, 2 bottom, 3 left of cell (x, y)

        /// Shared cell sides get one key: a bottom side is the next row's top, a right side the next column's left.
        var canonical: Edge {
            switch side {
            case 2: return Edge(x: x, y: y + 1, side: 0)
            case 1: return Edge(x: x + 1, y: y, side: 3)
            default: return self
            }
        }
    }

    private static func simplify(_ points: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
        guard points.count > 3 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let (a, b) = stack.popLast() {
            guard b > a + 1 else { continue }
            let pa = points[a], pb = points[b]
            let dx = pb.x - pa.x, dy = pb.y - pa.y
            let length = max(hypot(dx, dy), 1e-12)
            var worst = 0 as CGFloat, index = a
            for i in (a + 1)..<b {
                let p = points[i]
                let distance = abs(dy * (p.x - pa.x) - dx * (p.y - pa.y)) / length
                if distance > worst { worst = distance; index = i }
            }
            if worst > tolerance {
                keep[index] = true
                stack.append((a, index))
                stack.append((index, b))
            }
        }
        return points.enumerated().filter { keep[$0.offset] }.map(\.element)
    }
}
