import Foundation
import simd

/// A uniform grid over field space that makes the GPU distance to a `VectorOutline` exact everywhere with a short
/// loop: each cell lists every segment that can be the nearest one to any point of the cell, and keeps the distance
/// from the cell to the outline, so a far sample needs no loop at all.
/// Layout matches `OutlineInfo`, `GridCell` and the buffers that `outlineDistance` reads (`Shaders/Core/VectorOutline.h`).
struct OutlineGrid: Sendable, Equatable {
    /// One cell, 16 bytes, as `GridCell` in the shader.
    struct Cell: Sendable, Equatable {
        /// Start and length of the cell's segment list in `indices`.
        var offset: UInt32
        var count: UInt32
        /// A lower bound of the distance from any point of the cell to the outline (see `build`); 0 if a segment is at or
        /// within 1e-5 of the cell. When it is above 0, the cell has one sign everywhere: that of the cell centre.
        var lowerBound: Float
        /// 1 if the cell centre is inside the outline (`VectorOutline.contains`), else 0.
        var inside: UInt32
    }

    /// Cells per side over the unit square.
    let cellsPerSide: Int
    /// Row-major from the top-left.
    var cells: [Cell]
    /// Segment indices into `VectorOutline.segments`, grouped by cell, ascending within a cell.
    var indices: [UInt32]

    static let defaultCellsPerSide = 192

    /// Slack that keeps `lowerBound` a bound when the shader picks the neighbouring cell for a point on a cell edge.
    static let boundSlack = 1e-5

    /// - Requires: `cellsPerSide >= 1`; `outline.segments` is not empty.
    /// - Ensures: for every cell C (a closed box), let `M(C)` be an upper bound of the distance from any point of C to the
    ///   outline (the nearest of the segments' farthest-corner distances). The list of C holds every segment whose distance
    ///   to C is at most `M(C)`. So for a point p in C the minimum over the list equals the minimum over all segments, and
    ///   every segment that the line from C's centre to p crosses is in the list (it meets C, distance 0). The kept
    ///   boundary has winding 1 inside and 0 outside, so the sign at p is `inside` flipped by the parity of those
    ///   crossings. `lowerBound = max(d - boundSlack, 0)` with `d` the distance from C to the nearest segment.
    /// Method: top down. `M(child) <= M(parent)` (the segment that gives the parent its bound is at most as far from a
    /// part of the parent), so every segment a child needs is in its parent's list: a child filters its parent's list,
    /// from a root whose list is every segment. No cell scans all segments, and the bounds come from the same four corner
    /// distances that give each candidate's distance.
    static func build(_ outline: VectorOutline, cellsPerSide: Int = defaultCellsPerSide) -> OutlineGrid {
        precondition(cellsPerSide >= 1 && !outline.segments.isEmpty, "OutlineGrid.build: bad input")
        let n = cellsPerSide
        let segments = outline.segments.map { Segment(a: Point(Double($0.x), Double($0.y)), b: Point(Double($0.z), Double($0.w))) }
        // Cells per side from the root (1) to the grid: each level halves the next one, rounding up.
        var sizes = [n]
        while sizes[sizes.count - 1] > 1 { sizes.append((sizes[sizes.count - 1] + 1) / 2) }
        sizes.reverse()
        let h = 1.0 / Double(n)
        // The root cell is the unit square: its list is every segment, and its nearest segment is the nearest of all.
        let root = Self.box(0, 0, n, n, h)
        var level = Level(start: [0, segments.count], list: (0..<segments.count).map { Int32($0) }, bound: [.infinity],
                          nearest: [segments.map { $0.distances(to: root).near }.min() ?? 0])
        for k in 1..<sizes.count {
            level = refine(level, size: sizes[k], span: 1 << (sizes.count - 1 - k), segments: segments, n: n)
        }
        let inside = centreInside(of: outline, cellsPerSide: n)
        let cells = (0..<(n * n)).map { index in
            Cell(offset: UInt32(level.start[index]), count: UInt32(level.start[index + 1] - level.start[index]),
                 lowerBound: Float(max(level.nearest[index] - boundSlack, 0)), inside: UInt32(inside[index]))
        }
        return OutlineGrid(cellsPerSide: n, cells: cells, indices: level.list.map { UInt32($0) })
    }

    /// The cells of one level of the build, row-major: each cell's list (`start` has one more entry than there are
    /// cells), its bound `M`, and the distance from the cell to the nearest segment.
    private struct Level {
        var start: [Int]
        var list: [Int32]
        var bound: [Double]
        var nearest: [Double]
    }

    /// The children of `parent` at `size` cells a side; a child covers `span` finest cells a side (clipped at the grid edge).
    private static func refine(_ parent: Level, size m: Int, span: Int, segments: [Segment], n: Int) -> Level {
        let h = 1.0 / Double(n)
        let parentSize = (m + 1) / 2
        var child = Level(start: [Int](repeating: 0, count: m * m + 1), list: [], bound: [Double](repeating: 0, count: m * m),
                          nearest: [Double](repeating: 0, count: m * m))
        child.list.reserveCapacity(parent.list.count * 2)
        var candidates: [(index: Int32, distance: Double)] = []
        segments.withUnsafeBufferPointer { segs in
            parent.list.withUnsafeBufferPointer { plist in
                for cy in 0..<m {
                    for cx in 0..<m {
                        let box = Self.box(cx * span, cy * span, min((cx + 1) * span, n), min((cy + 1) * span, n), h)
                        let p = (cy / 2) * parentSize + cx / 2
                        var upper = parent.bound[p]
                        var nearest = Double.infinity
                        candidates.removeAll(keepingCapacity: true)
                        for slot in parent.start[p]..<parent.start[p + 1] {
                            let seg = segs[Int(plist[slot])]
                            if seg.distance(toBoxOf: box) > upper { continue }
                            let (near, far) = seg.distances(to: box)
                            upper = min(upper, far)
                            nearest = min(nearest, near)
                            candidates.append((plist[slot], near))
                        }
                        for c in candidates where c.distance <= upper { child.list.append(c.index) }
                        let cell = cy * m + cx
                        child.start[cell + 1] = child.list.count
                        child.bound[cell] = upper
                        child.nearest[cell] = nearest
                    }
                }
            }
        }
        return child
    }

    private struct Segment {
        let a: Point
        let b: Point
        let ba: Point
        let inverseLength2: Double
        let lo: Point
        let hi: Point

        init(a: Point, b: Point) {
            self.a = a
            self.b = b
            ba = b - a
            inverseLength2 = 1 / max(simd_dot(ba, ba), 1e-300)
            lo = simd_min(a, b)
            hi = simd_max(a, b)
        }

        @inline(__always) func distance(from p: Point) -> Double {
            let t = min(max(simd_dot(p - a, ba) * inverseLength2, 0), 1)
            return simd_length(p - (a + t * ba))
        }

        /// Distance from the bounding box of the segment to a box (a lower bound of `distances(to:).near`).
        @inline(__always) func distance(toBoxOf box: (lo: Point, hi: Point)) -> Double {
            let gap = simd_max(simd_max(lo - box.hi, box.lo - hi), .zero)
            return simd_length(gap)
        }

        /// The distance from the segment to the closed box (0 if they meet), and the largest distance from a point of
        /// the box to the segment (a corner: the distance to a convex set is convex).
        func distances(to box: (lo: Point, hi: Point)) -> (near: Double, far: Double) {
            let c0 = distance(from: box.lo), c1 = distance(from: Point(box.hi.x, box.lo.y))
            let c2 = distance(from: box.hi), c3 = distance(from: Point(box.lo.x, box.hi.y))
            let far = max(max(c0, c1), max(c2, c3))
            if distance(toBoxOf: box) == 0, meets(box) { return (0, far) }
            let ends = min(OutlineGrid.distance(a, toBox: box), OutlineGrid.distance(b, toBox: box))
            return (min(min(c0, c1), min(c2, c3), ends), far)
        }

        private func meets(_ box: (lo: Point, hi: Point)) -> Bool {
            var t0 = 0.0, t1 = 1.0
            for axis in 0..<2 {
                if ba[axis] == 0 {
                    if a[axis] < box.lo[axis] || a[axis] > box.hi[axis] { return false }
                } else {
                    var ta = (box.lo[axis] - a[axis]) / ba[axis], tb = (box.hi[axis] - a[axis]) / ba[axis]
                    if ta > tb { swap(&ta, &tb) }
                    t0 = max(t0, ta); t1 = min(t1, tb)
                    if t0 > t1 { return false }
                }
            }
            return true
        }
    }

    /// The box of the finest cells `[x0, x1) x [y0, y1)`.
    private static func box(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ h: Double) -> (lo: Point, hi: Point) {
        (Point(Double(x0) * h, Double(y0) * h), Point(Double(x1) * h, Double(y1) * h))
    }

    typealias Point = SIMD2<Double>

    private static func distance(_ p: Point, toBox box: (lo: Point, hi: Point)) -> Double {
        simd_length(p - simd_clamp(p, box.lo, box.hi))
    }

    /// `VectorOutline.contains` at every cell centre, by one scan per row of centres (same arithmetic as `contains`).
    private static func centreInside(of outline: VectorOutline, cellsPerSide n: Int) -> [UInt8] {
        let nf = Float(n)
        func centre(_ i: Int) -> Float { (Float(i) + 0.5) / nf }
        var rows = [[(x: Float, direction: Int)]](repeating: [], count: n)
        for s in outline.segments {
            let lo = Int(((min(s.y, s.w) * nf) - 0.5).rounded(.down)) - 1, hi = Int(((max(s.y, s.w) * nf) - 0.5).rounded(.up)) + 1
            guard hi >= 0, lo < n else { continue }
            for row in max(lo, 0)...min(hi, n - 1) {
                if let hit = VectorOutline.crossing(s, y: centre(row)) { rows[row].append((hit.x, hit.direction)) }
            }
        }
        var inside = [UInt8](repeating: 0, count: n * n)
        for row in 0..<n {
            let sorted = rows[row].sorted { $0.x < $1.x }
            // suffix[k] = sum of directions of crossings k... (those to the right of a point between k-1 and k).
            var suffix = [Int](repeating: 0, count: sorted.count + 1)
            for k in stride(from: sorted.count - 1, through: 0, by: -1) { suffix[k] = suffix[k + 1] + sorted[k].direction }
            var k = 0
            for column in 0..<n {
                let x = centre(column)
                while k < sorted.count, !(sorted[k].x > x) { k += 1 }
                inside[row * n + column] = suffix[k] != 0 ? 1 : 0
            }
        }
        return inside
    }

    /// The CPU form of the GPU lookup (same arithmetic as `outlineDistance`), for tests.
    /// - Requires: `exactBand` is (outside, inside), both >= 0 (`.infinity`: always exact).
    /// - Ensures: for `p` in the unit square, if the true distance `d` has `d >= 0` and `d <= exactBand.x`, or `d < 0` and
    ///   `-d <= exactBand.y`, equals `outline.signedDistance(p)` up to float rounding; otherwise the result has the sign of
    ///   `d` and `|result| <= |d|` (a cell whose `lowerBound` is above the band of its side gives `+-lowerBound` with no
    ///   segment loop). Outside the unit square, the distance from `p` to `outline.bounds` (positive, and never more than
    ///   the true distance).
    func signedDistance(_ p: SIMD2<Float>, in outline: VectorOutline,
                        exactBand: SIMD2<Float> = SIMD2(.infinity, .infinity)) -> Float {
        if p.x < 0 || p.x > 1 || p.y < 0 || p.y > 1 {
            let lower = SIMD2(outline.bounds.x, outline.bounds.y), upper = SIMD2(outline.bounds.z, outline.bounds.w)
            return simd_length(p - simd_clamp(p, lower, upper))
        }
        let nf = Float(cellsPerSide)
        let cx = min(max(Int((p.x * nf).rounded(.down)), 0), cellsPerSide - 1)
        let cy = min(max(Int((p.y * nf).rounded(.down)), 0), cellsPerSide - 1)
        let cell = cells[cy * cellsPerSide + cx]
        if cell.lowerBound > (cell.inside != 0 ? exactBand.y : exactBand.x) { return cell.inside != 0 ? -cell.lowerBound : cell.lowerBound }
        let centre = SIMD2((Float(cx) + 0.5) / nf, (Float(cy) + 0.5) / nf)
        var inside = cell.inside != 0
        var best = Float.greatestFiniteMagnitude
        for k in Int(cell.offset)..<Int(cell.offset + cell.count) {
            let s = outline.segments[Int(indices[k])]
            best = min(best, VectorOutline.distance(from: p, toSegment: s).distance)
            if Self.crosses(centre, p, SIMD2(s.x, s.y), SIMD2(s.z, s.w)) { inside.toggle() }
        }
        return inside ? -best : best
    }

    private static func orient(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Float {
        (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
    }

    /// Whether the segment `ab` properly crosses `cp` (half-open on both lines, so a vertex counts once).
    private static func crosses(_ c: SIMD2<Float>, _ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Bool {
        guard (orient(c, p, a) > 0) != (orient(c, p, b) > 0) else { return false }
        return (orient(a, b, c) > 0) != (orient(a, b, p) > 0)
    }
}
