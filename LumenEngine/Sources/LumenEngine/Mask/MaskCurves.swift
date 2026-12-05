import Synchronization
import CoreGraphics
import Foundation
import simd

/// The exact path data for `fragment_MaskPath`: the shape's own cubic Béziers (lines and quadratics
/// raised to cubics, which is exact), split into pieces that are monotonic in x and y, in viewBox
/// units (the square that holds the viewBox, 0…1, y down). No flattening and no distance texture:
/// the shader solves each piece where a pixel's horizontal and vertical lines cross it.
struct MaskCurves {
    /// 48 bytes per piece, matching `MaskCurve` in Shaders.metal: p0, p1 | p2, p3 | bounds.
    var data: Data
    var count: Int
    /// Bounds of all pieces (x0, y0, x1, y1).
    var bounds: SIMD4<Float>

    private static let cache = Mutex<[String: MaskCurves]>([:])

    /// Curves for a vector-like source, or nil when the source has no path (image, node, `.bin`).
    static func curves(for source: MaskSpec.Source) -> MaskCurves? {
        switch source {
        case .node, .image, .sdfFile: return nil
        default: break
        }
        let key = MaskGeometry.identity(source)
        if let cached = cache.withLock({ $0[key] }) { return cached }
        guard let shape = MaskGeometry.shape(for: source), let built = build(shape) else { return nil }
        cache.withLock { $0[key] = built }
        return built
    }

    typealias Cubic = (SIMD2<Double>, SIMD2<Double>, SIMD2<Double>, SIMD2<Double>)

    static func build(_ shape: VectorShape) -> MaskCurves? {
        let view = shape.viewBox
        guard view.width > 0, view.height > 0 else { return nil }
        let side = Double(max(view.width, view.height))
        let origin = SIMD2(Double(view.midX) - side / 2, Double(view.midY) - side / 2)
        func unit(_ p: CGPoint) -> SIMD2<Double> { (SIMD2(Double(p.x), Double(p.y)) - origin) / side }

        var pieces: [Cubic] = []
        for part in shape.parts {
            // An even-odd part is converted to nonzero contours once; nonzero parts keep their curves.
            let path = part.evenOdd ? part.path.normalized(using: .evenOdd) : part.path
            var contours = self.contours(of: path, map: unit)
            // Same orientation for every part, so touching or overlapping parts add, never cancel.
            // Holes keep their direction relative to their own part.
            if signedArea(contours) < 0 {
                contours = contours.map { contour in contour.reversed().map { cubic in (cubic.3, cubic.2, cubic.1, cubic.0) } }
            }
            for contour in contours {
                for cubic in contour { pieces.append(contentsOf: monotonic(cubic)) }
            }
        }
        guard !pieces.isEmpty else { return nil }
        var data = Data(capacity: pieces.count * 48)
        var low = SIMD2<Double>(repeating: .infinity), high = SIMD2<Double>(repeating: -.infinity)
        for c in pieces {
            let lo = simd_min(simd_min(c.0, c.1), simd_min(c.2, c.3))
            let hi = simd_max(simd_max(c.0, c.1), simd_max(c.2, c.3))
            low = simd_min(low, lo); high = simd_max(high, hi)
            let values: [Float] = [c.0.x, c.0.y, c.1.x, c.1.y, c.2.x, c.2.y, c.3.x, c.3.y, lo.x, lo.y, hi.x, hi.y].map(Float.init)
            values.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        return MaskCurves(data: data, count: pieces.count,
                          bounds: SIMD4(Float(low.x), Float(low.y), Float(high.x), Float(high.y)))
    }

    /// Closed contours as cubics. Lines and quadratics are raised to cubics exactly; open subpaths close.
    static func contours(of path: CGPath, map: (CGPoint) -> SIMD2<Double>) -> [[Cubic]] {
        var contours: [[Cubic]] = []
        var current: [Cubic] = []
        var start = SIMD2<Double>.zero, last = SIMD2<Double>.zero
        func line(to p: SIMD2<Double>) {
            if p != last { current.append((last, last + (p - last) / 3, last + 2 * (p - last) / 3, p)) }
            last = p
        }
        func finish() {
            if !current.isEmpty || last != start { line(to: start) }
            if !current.isEmpty { contours.append(current) }
            current = []
        }
        path.applyWithBlock { pointer in
            let e = pointer.pointee
            switch e.type {
            case .moveToPoint:
                finish()
                start = map(e.points[0]); last = start
            case .addLineToPoint:
                line(to: map(e.points[0]))
            case .addQuadCurveToPoint:
                let c = map(e.points[0]), p = map(e.points[1])
                current.append((last, last + 2 * (c - last) / 3, p + 2 * (c - p) / 3, p))
                last = p
            case .addCurveToPoint:
                let p = map(e.points[2])
                current.append((last, map(e.points[0]), map(e.points[1]), p))
                last = p
            case .closeSubpath:
                finish()
                last = start
            @unknown default:
                break
            }
        }
        finish()
        return contours
    }

    /// Signed area (shoelace on the control polygons; the sign is what matters).
    static func signedArea(_ contours: [[Cubic]]) -> Double {
        var area = 0.0
        for contour in contours {
            for c in contour {
                for (a, b) in [(c.0, c.1), (c.1, c.2), (c.2, c.3)] { area += a.x * b.y - b.x * a.y }
            }
        }
        return area / 2
    }

    /// Split a cubic at the parameters where dx/dt or dy/dt is 0, so each piece is monotonic.
    static func monotonic(_ c: Cubic) -> [Cubic] {
        var ts: [Double] = []
        for axis in 0..<2 {
            let p0 = c.0[axis], p1 = c.1[axis], p2 = c.2[axis], p3 = c.3[axis]
            // B'(t)/3 = a t² + b t + c
            let a = -p0 + 3 * p1 - 3 * p2 + p3, b = 2 * (p0 - 2 * p1 + p2), k = p1 - p0
            if abs(a) < 1e-12 {
                if abs(b) > 1e-12 { ts.append(-k / b) }
            } else {
                let disc = b * b - 4 * a * k
                if disc >= 0 {
                    let r = disc.squareRoot()
                    ts.append((-b + r) / (2 * a)); ts.append((-b - r) / (2 * a))
                }
            }
        }
        let cuts = ts.filter { $0 > 1e-9 && $0 < 1 - 1e-9 }.sorted()
        var pieces: [Cubic] = []
        var rest = c
        var consumed = 0.0
        for t in cuts {
            let local = (t - consumed) / (1 - consumed)
            let (left, right) = split(rest, at: local)
            pieces.append(left)
            rest = right
            consumed = t
        }
        pieces.append(rest)
        // Drop pieces with no extent (they cross nothing).
        return pieces.filter { simd_length($0.3 - $0.0) > 1e-12 || simd_length($0.1 - $0.0) > 1e-12 }
    }

    static func split(_ c: Cubic, at t: Double) -> (Cubic, Cubic) {
        let ab = c.0 + (c.1 - c.0) * t, bc = c.1 + (c.2 - c.1) * t, cd = c.2 + (c.3 - c.2) * t
        let abc = ab + (bc - ab) * t, bcd = bc + (cd - bc) * t
        let m = abc + (bcd - abc) * t
        return ((c.0, ab, abc, m), (m, bcd, cd, c.3))
    }
}
