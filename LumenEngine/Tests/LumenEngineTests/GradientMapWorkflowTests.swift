import Metal
import XCTest
@testable import LumenEngine

/// The gradient-map workflow passes: Blur (variable Gaussian), InkNoise (noise on the ink before the map) and
/// SmudgeStroke (the smudge tool), all on a density image.
final class GradientMapWorkflowTests: XCTestCase {
    private let size = 256

    private func render(_ json: String) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    /// `node` wraps a white bar (x 0.2..0.8, 0.3 canvas heights thick, centred) on black. `node` is the head after
    /// `"type":"`, for example `Blur","id":"b","props":{…}`.
    private let bar = """
        {"type":"Group","id":"g","children":[{"type":"SolidColor","id":"k","props":{"color":"#000000"}},
          {"type":"Line","id":"bar","props":{"color":"#ffffff","thickness":0.3,"capStart":"square","capEnd":"square",
            "pointA":{"x":0.2,"y":0.5},"pointB":{"x":0.8,"y":0.5}}}]}
        """

    private func node(_ head: String, _ child: String) -> String { #"{"type":"\#(head),"children":[\#(child)]}"# }

    private func scene(_ root: String) -> String {
        #"{"schemaVersion":1,"canvas":{"width":\#(size),"height":\#(size)},"root":\#(root)}"#
    }

    private func barScene(_ head: String) -> String { scene(node(head, bar)) }

    private func encoded(_ v: Float) -> Float { v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055 }
    private func d(_ f: FrameReadback, _ x: Int, _ y: Int) -> Float { encoded(f.pixels[y * size + x].x) }

    // MARK: Blur

    func testBlurIsGaussianAndPointsAreLocal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Sigma 4: at the edge (between rows 88 and 89 here) the density is about one half; 6 px outside it is
        // small but not zero.
        let f = try render(barScene(#"Blur","id":"b","props":{"sigma":4}"#))
        XCTAssertEqual(d(f, 128, 88), 0.5, accuracy: 0.12)
        XCTAssertGreaterThan(d(f, 128, 82), 0.01)
        XCTAssertLessThan(d(f, 128, 82), 0.15)
        // A point with sigma 16 at the left end softens the edge there, not at the right end.
        let p = try render(barScene(#"Blur","id":"b","props":{"sigma":0,"points":[{"x":0.25,"y":0.35,"reach":0.08,"sigma":16}]}"#))
        XCTAssertGreaterThan(d(p, 64, 78), 0.1, "soft near the point")
        XCTAssertLessThan(d(p, 190, 84), 0.01, "sharp far from it")
    }

    func testBlurStretchSmearsAlongItsAngle() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Stretch 4 along 0° (horizontal): the bar's ends spread far, its top edge little.
        let f = try render(barScene(#"Blur","id":"b","props":{"sigma":3,"stretch":4,"angle":0}"#))
        XCTAssertGreaterThan(d(f, 40, 128), 0.05, "ink spreads past the left end (x ~51)")
        XCTAssertLessThan(d(f, 128, 80), 0.05, "little spread above the top edge")
    }

    // MARK: InkNoise

    func testInkNoiseLeavesPaperCleanAndBreaksInk() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let f = try render(barScene(#"InkNoise","id":"n","props":{"amount":0.3,"size":1.5,"floor":0.1,"seed":3}"#))
        let paper = (20..<60).map { d(f, $0, 30) }
        XCTAssertLessThan(paper.max() ?? 1, 0.01, "no noise on bare paper")
        let ink = (60..<196).map { d(f, $0, 128) }
        let mean = ink.reduce(0, +) / Float(ink.count)
        let spread = sqrt(ink.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(ink.count))
        XCTAssertGreaterThan(spread, 0.05, "the ink carries noise")
        // fade 0.5 at a point thins the ink there.
        let t = try render(barScene(#"InkNoise","id":"n","props":{"amount":0,"points":[{"x":0.3,"y":0.5,"reach":0.05,"fade":0.5}]}"#))
        XCTAssertEqual(d(t, 77, 128), 0.5, accuracy: 0.05)
        XCTAssertGreaterThan(d(t, 180, 128), 0.99)
    }

    // MARK: SmudgeStroke

    func testSmudgeStrokeDragsInkAlongTheStroke() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A stroke from inside the bar's left end (x 0.25) out to x 0.05: ink is dragged left past the end (x ~51)
        // and fades with distance; the right end stays as it was.
        let json = barScene(#"SmudgeStroke","id":"s","props":{"strokes":[{"from":{"x":0.25,"y":0.5},"to":{"x":0.05,"y":0.5},"radius":20,"carry":30,"strength":1,"soften":1,"hardness":0.5}]}"#)
        let f = try render(json)
        let near = d(f, 40, 128), far = d(f, 18, 128)
        XCTAssertGreaterThan(near, 0.3, "ink just past the end")
        XCTAssertGreaterThan(near, far + 0.1, "less ink farther along")
        XCTAssertLessThan(d(f, 215, 128), 0.01, "nothing past the right end")
    }

    func testSmudgeStrokeSmoothsNoise() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Noise on the bar, then a stroke along it: the carried ink averages the noise along the stroke.
        let noisy = #"InkNoise","id":"n","props":{"amount":0.3,"size":1.5,"seed":3}"#
        let raw = try render(barScene(noisy))
        let stroke = #"SmudgeStroke","id":"s","props":{"strokes":[{"from":{"x":0.2,"y":0.5},"to":{"x":0.8,"y":0.5},"radius":60,"carry":40,"strength":1,"soften":1,"hardness":0.8}]}"#
        let smudged = try render(scene(node(stroke, node(noisy, bar))))
        func spread(_ f: FrameReadback) -> Float {
            let v = (90..<170).map { self.d(f, $0, 128) }
            let m = v.reduce(0, +) / Float(v.count)
            return sqrt(v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Float(v.count))
        }
        XCTAssertLessThan(spread(smudged), spread(raw) * 0.6)
    }
}
