import Metal
import XCTest
@testable import LumenEngine

/// Native InkFringe: a text layer over its backdrop with one blur per colour channel.
final class InkFringeTests: XCTestCase {
    /// Teal backdrop, a yellow bar (a stand-in for a glyph stem) as the layer.
    private func scene(_ props: String) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":128,"height":128},
         "root":{"type":"Group","id":"root","children":[
           {"type":"InkFringe","id":"fringe","props":{\(props)},"children":[
             {"type":"SolidColor","id":"teal","props":{"color":"#399FB7"}},
             {"type":"Line","id":"bar","props":{"color":"#EDF11E","thickness":0.3,"capStart":"square","capEnd":"square",
               "pointA":{"x":0.1,"y":0.5},"pointB":{"x":0.9,"y":0.5}}}]}]}}
        """
    }

    private func column(_ json: String) throws -> [SIMD4<Float>] {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 128, height: 128)))
        return (0..<frame.height).map { frame.pixels[$0 * frame.width + frame.width / 2] }
    }

    func testAmountZeroKeepsTheSharpLayer() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let sharp = try column(scene(#""amount":0"#))
        // Bar spans rows 45..83: inside it is yellow (blue near 0), outside teal (blue high).
        XCTAssertLessThan(sharp[64].z, 0.15)
        XCTAssertGreaterThan(sharp[20].z, 0.3)
        XCTAssertGreaterThan(sharp[20].y, 0.2)
    }

    func testBlueEdgeSpreadsFartherThanGreen() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let plain = try column(scene(#""amount":0"#))
        let fringe = try column(scene(#""sigmaR":1.3,"sigmaG":0.8,"sigmaB":4"#))
        // Four rows outside the bar edge: the blue channel has taken ink (less blue), green has not.
        let row = 40
        XCTAssertLessThan(fringe[row].z, plain[row].z - 0.05, "blue spreads")
        XCTAssertEqual(fringe[row].y, plain[row].y, accuracy: 0.02, "green stays")
        // Far from the bar nothing changes, and the bar centre keeps its colour.
        XCTAssertEqual(fringe[5].z, plain[5].z, accuracy: 0.01)
        XCTAssertEqual(fringe[64].x, plain[64].x, accuracy: 0.03)
    }
}
