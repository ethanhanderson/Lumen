import Metal
import XCTest
@testable import LumenEngine

/// FilmGrain look controls: scatter (diffusion), chroma, fibres.
final class FilmGrainLookTests: XCTestCase {
    /// Left half red, right half blue (a thick vertical line covers the right half), under a FilmGrain.
    private func splitScene(_ grain: String, size: Int = 128) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},
         "root":{"type":"FilmGrain","id":"grain","props":{\(grain)},"children":[
          {"type":"Group","id":"plate","children":[
            {"type":"SolidColor","id":"red","props":{"color":"#ff0000"}},
            {"type":"Line","id":"blue","props":{"color":"#0000ff","thickness":2,"capStart":"square","capEnd":"square",
              "pointA":{"x":1.5,"y":-1},"pointB":{"x":1.5,"y":2}}}]}]}}
        """
    }

    private func render(_ json: String, size: Int) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    /// Share of pixels in the column `x` (render px) whose blue beats red.
    private func blueShare(_ frame: FrameReadback, x: Int) -> Float {
        let hits = (0..<frame.height).filter { y in
            let p = frame.pixels[y * frame.width + x]
            return p.z > p.x
        }
        return Float(hits.count) / Float(frame.height)
    }

    private let quiet = #""strength":0,"bias":0,"animated":false"#

    func testDefaultsDoNotScatter() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let frame = try render(splitScene(quiet), size: 128)
        // The edge sits at x = 0.5 of a 2-wide line centred at 1.5: x >= 64 is blue.
        XCTAssertEqual(blueShare(frame, x: 60), 0)
        XCTAssertEqual(blueShare(frame, x: 68), 1)
    }

    func testScatterMixesNearTheEdgeOnly() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let frame = try render(splitScene(quiet + #","scatter":4"#), size: 128)
        let near = blueShare(frame, x: 61)
        XCTAssertGreaterThan(near, 0.1, "blue stipples into the red 3 px from the edge")
        XCTAssertLessThan(near, 0.5)
        XCTAssertEqual(blueShare(frame, x: 30), 0, "no blue 34 px away")
    }

    func testScatterReachFollowsTheCanvas() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let json = splitScene(quiet + #","scatter":4"#, size: 128)
        let small = blueShare(try render(json, size: 128), x: 60)
        let large = blueShare(try render(json, size: 256), x: 120)
        XCTAssertEqual(small, large, accuracy: 0.1, "4 canvas px from the edge at 1x and 2x")
    }

    func testGreyGrainWithNoChroma() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let json = """
        {"schemaVersion":1,"canvas":{"width":64,"height":64},"root":{"type":"FilmGrain","props":
          {"strength":3,"bias":0,"animated":false,"sharpness":1,"chroma":0},"children":[
          {"type":"SolidColor","props":{"color":"#808080"}}]}}
        """
        let frame = try render(json, size: 64)
        var spread: Float = 0
        for p in frame.pixels {
            XCTAssertEqual(p.x, p.y, accuracy: 1e-3)
            XCTAssertEqual(p.y, p.z, accuracy: 1e-3)
            spread = max(spread, abs(p.x - frame.pixels[0].x))
        }
        XCTAssertGreaterThan(spread, 0.01, "the grain is there")
    }

    func testFibersLightenTheField() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        func mean(_ fibers: Double) throws -> Float {
            let json = """
            {"schemaVersion":1,"canvas":{"width":128,"height":128},"root":{"type":"FilmGrain","props":
              {"strength":0,"bias":0,"animated":false,"fibers":\(fibers),"fiberScale":5},"children":[
              {"type":"SolidColor","props":{"color":"#3050a0"}}]}}
            """
            let frame = try render(json, size: 128)
            return frame.pixels.map { ($0.x + $0.y + $0.z) / 3 }.reduce(0, +) / Float(frame.pixels.count)
        }
        XCTAssertGreaterThan(try mean(0.8), try mean(0) * 1.03)
    }
}
