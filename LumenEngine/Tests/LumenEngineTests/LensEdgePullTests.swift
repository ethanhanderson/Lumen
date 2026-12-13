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
        // A negative pull pinches the edge in.
        XCTAssertLessThan(lineColumn(try render(scene(lineX: 0.92, #","edgePull":-1,"edgeReach":0.5,"edgeWobble":0"#))), edge)
    }
}
