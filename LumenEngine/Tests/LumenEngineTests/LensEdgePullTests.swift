import Metal
import XCTest
@testable import LumenEngine

/// The native edge pull of `LensDistortion`: the scene's edges drawn outward, as if pulled, and the middle left alone.
final class LensEdgePullTests: XCTestCase {
    /// A grey canvas with a white vertical line at `x`, under a LensDistortion with no colour spread.
    private func scene(lineX: Double, _ props: String) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":128,"height":128},
         "root":{"type":"LensDistortion","id":"lens","props":{"spread":0,"lensBulge":0,"focusCenter":0\(props)},"children":[
          {"type":"Group","id":"plate","children":[
            {"type":"SolidColor","id":"grey","props":{"color":"#202020"}},
            {"type":"Line","id":"line","props":{"color":"#ffffff","thickness":0.02,"capStart":"square","capEnd":"square",
              "pointA":{"x":\(lineX),"y":-0.5},"pointB":{"x":\(lineX),"y":1.5}}}]}]}}
        """
    }

    private func render(_ json: String) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 128, height: 128)))
    }

    /// The column of the brightest pixel in row 64.
    private func lineColumn(_ frame: FrameReadback) -> Int {
        (0..<frame.width).max { frame.pixels[64 * frame.width + $0].x < frame.pixels[64 * frame.width + $1].x } ?? 0
    }

    func testZeroPullIsTheLensUnchanged() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let off = try render(scene(lineX: 0.92, #","edgePull":0,"edgeWobble":1"#))
        let plain = try render(scene(lineX: 0.92, ""))
        for (a, b) in zip(off.pixels, plain.pixels) { XCTAssertEqual(a.x, b.x, accuracy: 1e-4) }
    }

    func testPullDrawsTheEdgeOutwardAndLeavesTheMiddle() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let props = #","edgePull":1,"edgeReach":0.5,"edgeWobble":0"#
        let edge = lineColumn(try render(scene(lineX: 0.92, "")))
        let pulled = lineColumn(try render(scene(lineX: 0.92, props)))
        XCTAssertGreaterThan(pulled - edge, 2, "edge line at \(edge), pulled to \(pulled)")
        let middle = lineColumn(try render(scene(lineX: 0.55, "")))
        XCTAssertEqual(lineColumn(try render(scene(lineX: 0.55, props))), middle)
        // No cap: a stronger pull draws the edge further out.
        let one = lineColumn(try render(scene(lineX: 0.8, #","edgePull":1,"edgeReach":0.5,"edgeWobble":0"#)))
        let four = lineColumn(try render(scene(lineX: 0.8, #","edgePull":4,"edgeReach":0.5,"edgeWobble":0"#)))
        XCTAssertGreaterThan(four, one + 2, "pull 1 at \(one), pull 4 at \(four)")
        // A negative pull pinches the edge in.
        XCTAssertLessThan(lineColumn(try render(scene(lineX: 0.92, #","edgePull":-1,"edgeReach":0.5,"edgeWobble":0"#))), edge)
    }

    func testThePullHasNoSeamOnTheLeftMiddle() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Thin vertical stripes along the left edge: with wobble, the rows just above and below the centre row read
        // from nearly the same place, so the stripes do not break across the left middle (where atan2 jumps).
        let stripes = ##"{"type":"Line","id":"l0","props":{"color":"#ffffff","thickness":0.008,"capStart":"square","capEnd":"square","pointA":{"x":0.020,"y":-0.5},"pointB":{"x":0.020,"y":1.5}}},{"type":"Line","id":"l1","props":{"color":"#ffffff","thickness":0.008,"capStart":"square","capEnd":"square","pointA":{"x":0.045,"y":-0.5},"pointB":{"x":0.045,"y":1.5}}},{"type":"Line","id":"l2","props":{"color":"#ffffff","thickness":0.008,"capStart":"square","capEnd":"square","pointA":{"x":0.070,"y":-0.5},"pointB":{"x":0.070,"y":1.5}}},{"type":"Line","id":"l3","props":{"color":"#ffffff","thickness":0.008,"capStart":"square","capEnd":"square","pointA":{"x":0.095,"y":-0.5},"pointB":{"x":0.095,"y":1.5}}},{"type":"Line","id":"l4","props":{"color":"#ffffff","thickness":0.008,"capStart":"square","capEnd":"square","pointA":{"x":0.120,"y":-0.5},"pointB":{"x":0.120,"y":1.5}}},{"type":"Line","id":"l5","props":{"color":"#ffffff","thickness":0.008,"capStart":"square","capEnd":"square","pointA":{"x":0.145,"y":-0.5},"pointB":{"x":0.145,"y":1.5}}},{"type":"Line","id":"l6","props":{"color":"#ffffff","thickness":0.008,"capStart":"square","capEnd":"square","pointA":{"x":0.170,"y":-0.5},"pointB":{"x":0.170,"y":1.5}}},{"type":"Line","id":"l7","props":{"color":"#ffffff","thickness":0.008,"capStart":"square","capEnd":"square","pointA":{"x":0.195,"y":-0.5},"pointB":{"x":0.195,"y":1.5}}}"##
        let json = """
        {"schemaVersion":1,"canvas":{"width":128,"height":128},
         "root":{"type":"LensDistortion","id":"lens","props":{"spread":0,"focusCenter":0,"edgePull":1,"edgeReach":0.6,"edgeWobble":1},"children":[
          {"type":"Group","id":"plate","children":[{"type":"SolidColor","id":"grey","props":{"color":"#000000"}},\(stripes)]}]}}
        """
        let frame = try render(json)
        for x in 0..<28 {
            let above = frame.pixels[63 * 128 + x].x, below = frame.pixels[64 * 128 + x].x
            XCTAssertLessThan(abs(above - below), 0.25, "column \(x): \(above) above, \(below) below")
        }
    }

    func testAStrongPullNeverFoldsThePicture() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // One line near the edge under a very strong pull: a map that folds over would show it twice.
        for pull in [2.0, 8.0, 30.0] {
            let frame = try render(scene(lineX: 0.9, ##","edgePull":\##(pull),"edgeReach":0.4,"edgeWobble":0"##))
            var runs = 0, inRun = false
            for x in 64..<128 {
                let bright = frame.pixels[64 * 128 + x].x > 0.5
                if bright && !inRun { runs += 1 }
                inRun = bright
            }
            XCTAssertLessThanOrEqual(runs, 1, "pull \(pull) shows the line \(runs) times")
        }
    }

    func testTiltShiftBlursTheTopAndKeepsTheMiddleSharp() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A sharp vertical line: with tilt shift its centre row stays sharp and its top rows spread out.
        let frame = try render(scene(lineX: 0.5, #","edgeTiltShift":6"#))
        func peak(_ y: Int) -> Float { (60..<68).map { frame.pixels[y * 128 + $0].x }.max() ?? 0 }
        XCTAssertGreaterThan(peak(64), 0.9, "middle")
        XCTAssertLessThan(peak(4), 0.7, "top")
    }

    func testEdgeChromaSplitsColourAtTheEdgeOnly() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A white line near the edge picks up colour (channels differ); one in the middle stays white.
        func spread(_ lineX: Double, _ col: ClosedRange<Int>) throws -> Float {
            let frame = try render(scene(lineX: lineX, #","edgeChroma":4,"edgeReach":0.4"#))
            return col.map { let p = frame.pixels[64 * 128 + $0]; return max(p.x, p.y, p.z) - min(p.x, p.y, p.z) }.max() ?? 0
        }
        XCTAssertGreaterThan(try spread(0.95, 112...127), 0.15, "edge")
        XCTAssertLessThan(try spread(0.5, 56...72), 0.05, "middle")
    }

    func testABoxPullsOnlyTheEdgesOfWhatIsInIt() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A box over the middle 40%: a line near its right edge moves out, a line through its centre stays.
        let box = #","edgeReach":0.3,"edgeWobble":0,"edgeBoxX":0.5,"edgeBoxY":0.5,"edgeBoxWidth":0.4,"edgeBoxHeight":0.4"#
        let nearEdge = lineColumn(try render(scene(lineX: 0.68, #","edgePull":3"# + box)))
        let plainEdge = lineColumn(try render(scene(lineX: 0.68, "")))
        XCTAssertGreaterThan(nearEdge, plainEdge + 2, "edge line at \(nearEdge), plain at \(plainEdge)")
        let middle = lineColumn(try render(scene(lineX: 0.5, #","edgePull":3"# + box)))
        let plainMiddle = lineColumn(try render(scene(lineX: 0.5, "")))
        XCTAssertLessThanOrEqual(abs(middle - plainMiddle), 1, "middle line at \(middle), plain at \(plainMiddle)")
    }
}
