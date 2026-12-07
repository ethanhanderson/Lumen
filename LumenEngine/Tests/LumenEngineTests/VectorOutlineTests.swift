import CoreGraphics
import Foundation
import Metal
import simd
import XCTest
@testable import LumenEngine

/// Live vector shapes (I-VEC-LIVE): `VectorOutline`, `OutlineGrid`, `VectorShapeBuffers` and the GPU
/// `outlineDistance` (through `kernelOutlineProbe`). Fixtures: the marks in `TestFixtures/VectorSDF`.
final class VectorOutlineTests: XCTestCase {
    private func svg(_ name: String) -> URL { VectorSDFTests.fixtures.appendingPathComponent("\(name).svg") }

    private func outline(_ name: String) throws -> VectorOutline {
        try VectorOutline.make(SVGParser.parse(data: Data(contentsOf: svg(name))))
    }

    private func outline(svgText: String) throws -> VectorOutline {
        try VectorOutline.make(SVGParser.parse(data: Data(svgText.utf8)))
    }

    /// Deterministic points over [-0.25, 1.25]², so the edge cells and the far field are covered.
    private func points(_ count: Int, seed: UInt64 = 0x5EED) -> [SIMD2<Float>] {
        var state = seed
        func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(state >> 40) / Float(1 << 24)
        }
        return (0..<count).map { _ in SIMD2(next() * 1.5 - 0.25, next() * 1.5 - 0.25) }
    }

    static func inUnitSquare(_ p: SIMD2<Float>) -> Bool { p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1 }

    // MARK: Outline

    func testCircleDistanceIsExact() throws {
        // viewBox 100, circle r 40 at the centre: field scale 0.9 / 100, so r = 0.36 at (0.5, 0.5).
        let circle = try outline(svgText: #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><circle cx="50" cy="50" r="40"/></svg>"#)
        for p in points(2000) {
            let expected = simd_length(p - SIMD2(0.5, 0.5)) - 0.36
            XCTAssertEqual(circle.signedDistance(p), expected, accuracy: 2e-4, "at \(p)")
        }
    }

    func testUnionDropsBuriedAndSharedEdges() throws {
        // Two overlapping squares and one touching square: the kept boundary is the outline of the union only.
        let union = try outline(svgText: #"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
          <rect x="10" y="10" width="40" height="40"/><rect x="30" y="30" width="40" height="40"/>
          <rect x="70" y="30" width="20" height="40"/>
        </svg>
        """#)
        for segment in union.segments {
            let a = SIMD2(segment.x, segment.y), b = SIMD2(segment.z, segment.w)
            let mid = (a + b) / 2
            let d = simd_normalize(b - a)
            let left = SIMD2(d.y, -d.x)  // y down: the inside side (`VectorOutline.segments`)
            XCTAssertTrue(union.contains(mid + left * 1e-3), "inside must be on the left of \(segment)")
            XCTAssertFalse(union.contains(mid - left * 1e-3), "outside must be on the right of \(segment)")
        }
        // The shared edge at x = 70 (field 0.05 + 0.63 = 0.68) between 30 and 70 must be gone: a point on it is deep inside.
        XCTAssertLessThan(union.signedDistance(SIMD2(0.68, 0.5)), -0.01)
    }

    func testHoleAndEvenOdd() throws {
        // Mark 46 has a round hole in the middle.
        let burst = try outline("46")
        XCTAssertFalse(burst.contains(SIMD2(0.5, 0.5)), "the hole centre must be outside")
        XCTAssertGreaterThan(burst.signedDistance(SIMD2(0.5, 0.5)), 0)
        // An even-odd ring: two concentric circles in one path.
        let ring = try outline(svgText: #"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><path fill-rule="evenodd"
          d="M10,50 A40,40 0 1,0 90,50 A40,40 0 1,0 10,50 Z M30,50 A20,20 0 1,0 70,50 A20,20 0 1,0 30,50 Z"/></svg>
        """#)
        XCTAssertFalse(ring.contains(SIMD2(0.5, 0.5)))
        XCTAssertTrue(ring.contains(SIMD2(0.5, 0.5 + 0.27)))
    }

    func testOutlinePlacementMatchesTheBakedField() throws {
        // The outline sits where the 512² `.webCompatible` field put the shape: the sign agrees at every texel
        // centre more than 1.5 texels from the edge, and the distance agrees to within a texel.
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let compiler = try SDFCompiler()
        let n = 512
        for mark in VectorSDFTests.marks {
            let shape = try SVGParser.parse(data: Data(contentsOf: svg(mark)))
            let outline = try VectorOutline.make(shape)
            let field = try compiler.readDistances(compiler.compile(.svg(svg(mark)), options: .webCompatible))
            var worst: Float = 0
            for y in stride(from: 0, to: n, by: 8) {
                for x in stride(from: 0, to: n, by: 8) {
                    let p = SIMD2(Float(x) + 0.5, Float(y) + 0.5) / Float(n)
                    let baked = field[y * n + x], live = outline.signedDistance(p)
                    if abs(baked) > 1.5 / Float(n) {
                        XCTAssertEqual(baked > 0, live > 0, "mark \(mark): sign at \(p)")
                    }
                    worst = max(worst, abs(baked - live))
                }
            }
            XCTAssertLessThan(worst * Float(n), 1.0, "mark \(mark): distance differs by \(worst * Float(n)) texels")
        }
    }

    // MARK: Grid

    func testGridMatchesBruteForce() throws {
        for mark in ["25", "46", "82", "89", "101"] {
            let outline = try outline(mark)
            let grid = OutlineGrid.build(outline)
            XCTAssertEqual(grid.cells.count, grid.cellsPerSide * grid.cellsPerSide)
            for p in points(10_000) {
                let exact = outline.signedDistance(p), fast = grid.signedDistance(p, in: outline)
                if Self.inUnitSquare(p) {
                    XCTAssertEqual(fast, exact, accuracy: 1e-6, "mark \(mark) at \(p)")
                } else {
                    XCTAssertGreaterThan(fast, 0, "mark \(mark) at \(p): outside the square must be outside")
                    XCTAssertLessThanOrEqual(fast, exact + 1e-6, "mark \(mark) at \(p): must be a lower bound")
                }
            }
        }
    }

    /// The `exactBand` contract of the CPU mirror (outside, inside): exact within the band of the side of the point; beyond
    /// it, the sign of the true distance and a magnitude that never exceeds it.
    func testGridExactBandContract() throws {
        for mark in ["25", "46", "82", "101"] {
            let outline = try outline(mark)
            let grid = OutlineGrid.build(outline)
            for band in [SIMD2<Float>(0, 0), SIMD2(0.02, 0.02), SIMD2(0.05, 0.05), SIMD2(0.01, 0.06), SIMD2(0, 0.04)] {
                var far = 0
                for p in points(10_000) where Self.inUnitSquare(p) {
                    let exact = outline.signedDistance(p), got = grid.signedDistance(p, in: outline, exactBand: band)
                    if abs(exact) <= (exact < 0 ? band.y : band.x) {
                        XCTAssertEqual(got, exact, accuracy: 1e-6, "mark \(mark) band \(band) at \(p)")
                    } else {
                        far += 1
                        XCTAssertEqual(got < 0, exact < 0, "mark \(mark) band \(band) at \(p): sign")
                        XCTAssertLessThanOrEqual(abs(got), abs(exact) + 1e-6, "mark \(mark) band \(band) at \(p): not a lower bound")
                    }
                }
                if band.x > 0 { XCTAssertGreaterThan(far, 1000, "mark \(mark) band \(band): the far path was not exercised") }
            }
        }
    }

    // MARK: GPU

    /// Runs `kernelOutlineProbe` on `probe` with `exactBand`; returns (distance, normal.x, normal.y, 0) per point.
    private func probeGPU(_ probe: [SIMD2<Float>], buffers: VectorShapeBuffers, band: SIMD2<Float>, device: MTLDevice,
                          queue: MTLCommandQueue, pipeline: MTLComputePipelineState) throws -> [SIMD4<Float>] {
        var count = UInt32(probe.count)
        var band = band
        var info = buffers.info
        let input = try XCTUnwrap(device.makeBuffer(bytes: probe, length: probe.count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared))
        let output = try XCTUnwrap(device.makeBuffer(length: probe.count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared))
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(commands.makeComputeCommandEncoder())
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(input, offset: 0, index: 0)
        encoder.setBuffer(output, offset: 0, index: 1)
        encoder.setBytes(&info, length: MemoryLayout<OutlineInfo>.stride, index: 2)
        encoder.setBuffer(buffers.cells, offset: 0, index: 3)
        encoder.setBuffer(buffers.cellSegments, offset: 0, index: 4)
        encoder.setBytes(&count, length: 4, index: 5)
        encoder.setBytes(&band, length: MemoryLayout<SIMD2<Float>>.stride, index: 6)
        encoder.dispatchThreads(MTLSize(width: probe.count, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        let results = output.contents().bindMemory(to: SIMD4<Float>.self, capacity: probe.count)
        return Array(UnsafeBufferPointer(start: results, count: probe.count))
    }

    func testGPUDistanceMatchesTheCPU() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw XCTSkip("No Metal device") }
        let context = try MetalContext(device: device)
        let pipeline = try context.pipelines.compute(name: "kernelOutlineProbe")
        for mark in ["25", "46", "82", "101"] {
            let outline = try outline(mark)
            let buffers = try VectorShapeBuffers(outline: outline, grid: OutlineGrid.build(outline), device: device)
            let probe = points(10_000)
            let results = try probeGPU(probe, buffers: buffers, band: SIMD2(.infinity, .infinity), device: device, queue: queue, pipeline: pipeline)
            var gradientMisses = 0
            for (index, p) in probe.enumerated() where Self.inUnitSquare(p) {
                let expected = outline.signedDistance(p)
                XCTAssertEqual(results[index].x, expected, accuracy: 1e-5, "mark \(mark) at \(p)")
                let normal = SIMD2(results[index].y, results[index].z)
                XCTAssertEqual(simd_length(normal), 1, accuracy: 1e-3, "mark \(mark): normal at \(p) is not unit")
                // The normal is the gradient: a small step along it raises the distance by the step.
                let step: Float = 1e-4
                // Points on the medial axis have no gradient; allow at most 0.5 % of them.
                if abs(outline.signedDistance(p + normal * step) - expected - step) > 2e-5 { gradientMisses += 1 }
            }
            XCTAssertLessThanOrEqual(gradientMisses, probe.count / 200, "mark \(mark): \(gradientMisses) normals are not the gradient")
        }
    }

    /// The `exactBand` contract on the GPU: exact (distance and normal) within the band; beyond it, the sign of the true
    /// distance and a magnitude that never exceeds it.
    func testGPUExactBandContract() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw XCTSkip("No Metal device") }
        let context = try MetalContext(device: device)
        let pipeline = try context.pipelines.compute(name: "kernelOutlineProbe")
        for mark in ["25", "82", "101"] {
            let outline = try outline(mark)
            let grid = OutlineGrid.build(outline)
            let buffers = try VectorShapeBuffers(outline: outline, grid: grid, device: device)
            let probe = points(10_000)
            for band in [SIMD2<Float>(0, 0), SIMD2(0.02, 0.02), SIMD2(0.05, 0.05), SIMD2(0.01, 0.06), SIMD2(0, 0.04)] {
                let results = try probeGPU(probe, buffers: buffers, band: band, device: device, queue: queue, pipeline: pipeline)
                var far = 0
                for (index, p) in probe.enumerated() where Self.inUnitSquare(p) {
                    let exact = outline.signedDistance(p), got = results[index].x
                    if abs(exact) <= (exact < 0 ? band.y : band.x) {
                        XCTAssertEqual(got, exact, accuracy: 1e-5, "mark \(mark) band \(band) at \(p)")
                        XCTAssertEqual(simd_length(SIMD2(results[index].y, results[index].z)), 1, accuracy: 1e-3)
                    } else {
                        far += 1
                        XCTAssertEqual(got < 0, exact < 0, "mark \(mark) band \(band) at \(p): sign")
                        XCTAssertLessThanOrEqual(abs(got), abs(exact) + 1e-5, "mark \(mark) band \(band) at \(p): not a lower bound")
                    }
                }
                if band.x > 0 { XCTAssertGreaterThan(far, 1000, "mark \(mark) band \(band): the far path was not exercised") }
            }
        }
    }

    func testOutlineInfoLayoutMatchesTheShader() {
        XCTAssertEqual(MemoryLayout<OutlineInfo>.stride, 32)
        XCTAssertEqual(MemoryLayout<OutlineInfo>.offset(of: \.bounds), 16)
        // GridCell (VectorOutline.h): offset, count, lowerBound, inside.
        XCTAssertEqual(MemoryLayout<OutlineGrid.Cell>.stride, 16)
        XCTAssertEqual(MemoryLayout<OutlineGrid.Cell>.offset(of: \.count), 4)
        XCTAssertEqual(MemoryLayout<OutlineGrid.Cell>.offset(of: \.lowerBound), 8)
        XCTAssertEqual(MemoryLayout<OutlineGrid.Cell>.offset(of: \.inside), 12)
        XCTAssertEqual(MemoryLayout<SIMD4<Float>>.stride, 16)  // float4 segments
    }

    func testBuffersHoldTheOutlineAndGrid() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let outline = try outline("82")
        let grid = OutlineGrid.build(outline)
        let buffers = try VectorShapeBuffers(outline: outline, grid: grid, device: device)
        XCTAssertEqual(buffers.info.segmentCount, UInt32(outline.segments.count))
        XCTAssertEqual(buffers.info.cellsPerSide, UInt32(grid.cellsPerSide))
        XCTAssertEqual(buffers.info.bounds, outline.bounds)
        let segments = buffers.cellSegments.contents().bindMemory(to: SIMD4<Float>.self, capacity: grid.indices.count)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: segments, count: grid.indices.count)), grid.indices.map { outline.segments[Int($0)] })
        let cells = buffers.cells.contents().bindMemory(to: OutlineGrid.Cell.self, capacity: grid.cells.count)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: cells, count: grid.cells.count)), grid.cells)
    }

    func testEmptyShapeThrows() throws {
        let shape = VectorShape(path: CGMutablePath(), viewBox: CGRect(x: 0, y: 0, width: 10, height: 10))
        XCTAssertThrowsError(try VectorOutline.make(shape)) { error in
            XCTAssertEqual(error as? VectorOutlineError, .empty)
        }
    }
}
