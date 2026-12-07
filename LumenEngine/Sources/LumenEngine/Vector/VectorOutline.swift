import CoreGraphics
import Foundation
import simd

/// The boundary of a vector shape's filled area as line segments in field space: the unit square, y down, with the
/// shape placed as `SDFCompiler.fitTransform` places it for `.viewBox` (so a shape sits where its baked field put it).
/// Live vector Glass measures distances against these segments on the GPU; nothing is rasterized (I-VEC-LIVE).
struct VectorOutline: Sendable, Equatable {
    /// `a.xy, b.xy` per segment, in field space. The filled area is on the left of `d = b - a` as seen on screen
    /// (y down), that is on the side of `(d.y, -d.x)`; the outward normal is `normalize((-d.y, d.x))`.
    var segments: [SIMD4<Float>]

    /// Source units → field space (`SDFCompiler.fitTransform` with `.viewBox`).
    var fitTransform: CGAffineTransform

    /// The bounds of `segments` in field space: min x, min y, max x, max y. Inside the unit square.
    var bounds: SIMD4<Float>

    /// Flatten tolerance in field units: 2⁻¹³, about 0.25 px on a 2000 px shape.
    static let defaultTolerance: Float = 1.0 / 8192

    /// Builds the outline of `shape`.
    /// - Requires: `tolerance > 0`.
    /// - Ensures: every part of `shape.parts` is flattened with its curves at `tolerance` (field units) and its own fill
    ///   rule; a flattened edge is kept only where filled area of the union of all parts lies on exactly one side of it
    ///   (buried edges, shared edges of touching parts and even-odd seams are dropped by an exact winding test, with
    ///   no raster); kept segments are oriented with the inside on the left; zero-length segments are dropped.
    /// - Throws: `VectorOutlineError.empty` if no boundary remains.
    static func make(_ shape: VectorShape, tolerance: Float = defaultTolerance) throws(VectorOutlineError) -> VectorOutline {
        var fit = SDFCompiler.fitTransform(for: shape, options: SDFCompileOptions(fit: .viewBox))
        var builder = OutlineBuilder()
        for part in shape.parts {
            guard let placed = part.path.copy(using: &fit) else { continue }
            builder.addPart(polylines: OutlineBuilder.polylines(of: placed, tolerance: Double(tolerance)), evenOdd: part.evenOdd)
        }
        let segments = builder.unionBoundary()
        guard let first = segments.first else { throw .empty }
        var bounds = SIMD4<Float>(min(first.x, first.z), min(first.y, first.w), max(first.x, first.z), max(first.y, first.w))
        for s in segments {
            bounds = SIMD4(min(bounds.x, min(s.x, s.z)), min(bounds.y, min(s.y, s.w)),
                           max(bounds.z, max(s.x, s.z)), max(bounds.w, max(s.y, s.w)))
        }
        return VectorOutline(segments: segments, fitTransform: fit, bounds: bounds)
    }

    /// Whether `p` (field space) is inside the union of the outline's filled area: the nonzero winding number of
    /// the kept, oriented segments.
    func contains(_ p: SIMD2<Float>) -> Bool {
        var winding = 0
        for s in segments {
            if let hit = Self.crossing(s, y: p.y), hit.x > p.x { winding += hit.direction }
        }
        return winding != 0
    }

    /// The CPU reference distance: exact signed distance from `p` (field space) to the nearest segment, negative
    /// inside (`contains`), positive outside. Brute force over all segments; tests compare the GPU and the grid with it.
    func signedDistance(_ p: SIMD2<Float>) -> Float {
        var best = Float.greatestFiniteMagnitude
        for s in segments { best = min(best, Self.distance(from: p, toSegment: s).distance) }
        return contains(p) ? -best : best
    }

    /// Where the segment crosses the horizontal line `y` (half-open: `a.y <= y` xor `b.y <= y`), and whether it goes
    /// up (+1, the inside is to the left of a point on the ray's far side) or down (-1). Same arithmetic as the grid.
    static func crossing(_ s: SIMD4<Float>, y: Float) -> (x: Float, direction: Int)? {
        let ay = s.y, by = s.w
        guard (ay <= y) != (by <= y) else { return nil }
        let x = s.x + (y - ay) * (s.z - s.x) / (by - ay)
        return (x, by < ay ? 1 : -1)
    }

    /// Distance from `p` to the segment and the closest point. Same arithmetic as `outlineDistance`.
    static func distance(from p: SIMD2<Float>, toSegment s: SIMD4<Float>) -> (distance: Float, closest: SIMD2<Float>) {
        let a = SIMD2(s.x, s.y), ba = SIMD2(s.z, s.w) - a
        let t = min(max(simd_dot(p - a, ba) / max(simd_dot(ba, ba), 1.0e-30), 0), 1)
        let q = a + t * ba
        return (simd_length(p - q), q)
    }
}

/// Exact union boundary of filled parts, in Double. Edges are split where they meet edges of other parts (or of their
/// own part), then each piece is kept if the union's area lies on exactly one side of it.
private struct OutlineBuilder {
    typealias Point = SIMD2<Double>

    private struct Edge {
        var a: Point
        var b: Point
        var part: Int
    }

    private var edges: [Edge] = []
    private var evenOdd: [Bool] = []
    private var partCount = 0

    private static let snap = 1e-10
    private static let probe = 1e-6
    private static let minPiece = 1e-9

    /// Closed polylines (no repeated last point) of a path flattened at `tolerance`.
    static func polylines(of path: CGPath, tolerance: Double) -> [[Point]] {
        let flat = path.flattened(threshold: CGFloat(max(tolerance, 1e-6)))
        var result: [[Point]] = []
        var current: [Point] = []
        func add(_ p: CGPoint) {
            let point = Point(Double(p.x), Double(p.y))
            if current.last != point { current.append(point) }
        }
        func finish() {
            if current.count > 1, current.first == current.last { current.removeLast() }
            if current.count >= 3 { result.append(current) }
            current = []
        }
        flat.applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint:
                finish()
                add(element.points[0])
            case .addLineToPoint:
                add(element.points[0])
            case .addQuadCurveToPoint:
                add(element.points[1])
            case .addCurveToPoint:
                add(element.points[2])
            case .closeSubpath:
                finish()
            @unknown default:
                break
            }
        }
        finish()
        return result
    }

    mutating func addPart(polylines: [[Point]], evenOdd isEvenOdd: Bool) {
        let index = partCount
        partCount += 1
        evenOdd.append(isEvenOdd)
        for line in polylines {
            for i in 0..<line.count {
                let a = line[i], b = line[(i + 1) % line.count]
                if a != b { edges.append(Edge(a: a, b: b, part: index)) }
            }
        }
    }

    // MARK: Row index

    private var bandCount = 1
    private var bandStart: [Int] = []
    private var bandEdges: [Int32] = []
    private var firstBand: [Int] = []

    private func band(of y: Double) -> Int { min(max(Int((y * Double(bandCount)).rounded(.down)), 0), bandCount - 1) }

    private mutating func buildIndex() {
        bandCount = max(16, min(1024, edges.count / 2))
        var counts = [Int](repeating: 0, count: bandCount + 1)
        firstBand = []
        firstBand.reserveCapacity(edges.count)
        for e in edges {
            let lo = band(of: min(e.a.y, e.b.y)), hi = band(of: max(e.a.y, e.b.y))
            firstBand.append(lo)
            for k in lo...hi { counts[k + 1] += 1 }
        }
        for k in 0..<bandCount { counts[k + 1] += counts[k] }
        bandStart = counts
        var fill = counts
        bandEdges = [Int32](repeating: 0, count: counts[bandCount])
        for (i, e) in edges.enumerated() {
            let lo = band(of: min(e.a.y, e.b.y)), hi = band(of: max(e.a.y, e.b.y))
            for k in lo...hi { bandEdges[fill[k]] = Int32(i); fill[k] += 1 }
        }
    }

    /// Whether any part covers `q` by its own fill rule.
    private func covered(_ q: Point) -> Bool {
        let k = band(of: q.y)
        var current = -1
        var winding = 0
        for slot in bandStart[k]..<bandStart[k + 1] {
            let e = edges[Int(bandEdges[slot])]
            if e.part != current {
                if current >= 0, evenOdd[current] ? (winding & 1) != 0 : winding != 0 { return true }
                current = e.part
                winding = 0
            }
            if (e.a.y <= q.y) != (e.b.y <= q.y) {
                let x = e.a.x + (q.y - e.a.y) * (e.b.x - e.a.x) / (e.b.y - e.a.y)
                if x > q.x { winding += e.b.y < e.a.y ? 1 : -1 }
            }
        }
        return current >= 0 && (evenOdd[current] ? (winding & 1) != 0 : winding != 0)
    }

    // MARK: Splitting

    private typealias Split = (t: Double, point: Point)

    private static func cross(_ u: Point, _ v: Point) -> Double { u.x * v.y - u.y * v.x }

    /// Parallel edges: only collinear overlap matters. Each end point of one edge that lies inside the other splits it.
    private func collinear(_ i: Int, _ j: Int, into splits: inout [[Split]]) {
        let e1 = edges[i], e2 = edges[j]
        let r = e1.b - e1.a, s = e2.b - e2.a
        let len1 = simd_length(r), len2 = simd_length(s)
        guard abs(Self.cross(e2.a - e1.a, r)) / len1 <= Self.snap, abs(Self.cross(e2.b - e1.a, r)) / len1 <= Self.snap else { return }
        for end in [e2.a, e2.b] {
            let t = simd_dot(end - e1.a, r) / (len1 * len1)
            if t * len1 > Self.snap, (1 - t) * len1 > Self.snap { splits[i].append((t, end)) }
        }
        for end in [e1.a, e1.b] {
            let u = simd_dot(end - e2.a, s) / (len2 * len2)
            if u * len2 > Self.snap, (1 - u) * len2 > Self.snap { splits[j].append((u, end)) }
        }
    }

    private func intersect(_ i: Int, _ j: Int, into splits: inout [[Split]]) {
        let e1 = edges[i], e2 = edges[j]
        let r = e1.b - e1.a, s = e2.b - e2.a
        let len1 = simd_length(r), len2 = simd_length(s)
        let rxs = Self.cross(r, s)
        if abs(rxs) <= 1e-12 * len1 * len2 {
            collinear(i, j, into: &splits)
            return
        }
        let qp = e2.a - e1.a
        let t = Self.cross(qp, s) / rxs, u = Self.cross(qp, r) / rxs
        let tol1 = Self.snap / len1, tol2 = Self.snap / len2
        guard t >= -tol1, t <= 1 + tol1, u >= -tol2, u <= 1 + tol2 else { return }
        let tInside = t > tol1 && t < 1 - tol1, uInside = u > tol2 && u < 1 - tol2
        guard tInside || uInside else { return }
        let x: Point
        if u <= tol2 { x = e2.a } else if u >= 1 - tol2 { x = e2.b }
        else if t <= tol1 { x = e1.a } else if t >= 1 - tol1 { x = e1.b }
        else { x = e1.a + r * t }
        if tInside { splits[i].append((t, x)) }
        if uInside { splits[j].append((u, x)) }
    }

    /// Splits at every crossing, T-junction and collinear overlap, found per row band.
    private func findSplits() -> [[Split]] {
        var splits = [[Split]](repeating: [], count: edges.count)
        var minX = [Double](), maxX = [Double]()
        minX.reserveCapacity(edges.count); maxX.reserveCapacity(edges.count)
        for e in edges { minX.append(min(e.a.x, e.b.x)); maxX.append(max(e.a.x, e.b.x)) }
        for k in 0..<bandCount {
            let list = bandEdges[bandStart[k]..<bandStart[k + 1]]
            for (n, ii) in list.enumerated() {
                let i = Int(ii)
                for jj in list.dropFirst(n + 1) {
                    let j = Int(jj)
                    guard max(firstBand[i], firstBand[j]) == k, minX[i] <= maxX[j], minX[j] <= maxX[i] else { continue }
                    intersect(i, j, into: &splits)
                }
            }
        }
        return splits
    }

    /// The kept, oriented pieces as Float segments, without duplicates.
    mutating func unionBoundary() -> [SIMD4<Float>] {
        guard !edges.isEmpty else { return [] }
        buildIndex()
        let splits = findSplits()
        var kept = Set<SIMD4<Float>>()
        var result: [SIMD4<Float>] = []
        for (i, e) in edges.enumerated() {
            var points = [e.a]
            points.append(contentsOf: splits[i].sorted { $0.t < $1.t }.map(\.point))
            points.append(e.b)
            for n in 0..<(points.count - 1) {
                let p0 = points[n], p1 = points[n + 1]
                let d = p1 - p0
                let length = simd_length(d)
                guard length >= Self.minPiece else { continue }
                let mid = (p0 + p1) / 2
                let left = Point(d.y, -d.x) / length * Self.probe
                let insideLeft = covered(mid + left), insideRight = covered(mid - left)
                guard insideLeft != insideRight else { continue }
                let (from, to) = insideLeft ? (p0, p1) : (p1, p0)
                let segment = SIMD4<Float>(Float(from.x), Float(from.y), Float(to.x), Float(to.y))
                guard SIMD2(segment.x, segment.y) != SIMD2(segment.z, segment.w), kept.insert(segment).inserted else { continue }
                result.append(segment)
            }
        }
        return result
    }
}

enum VectorOutlineError: Error, Equatable, CustomStringConvertible {
    /// The shape has no filled boundary (no parts, or every edge buried).
    case empty

    var description: String {
        switch self {
        case .empty: return "the vector shape has no filled boundary"
        }
    }
}
