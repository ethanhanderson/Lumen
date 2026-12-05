import Metal
import XCTest
@testable import LumenEngine

/// Native Distress (point-placed print wear) and FocusPeak (edge peaking on a density image).
final class DistressFocusPeakTests: XCTestCase {
    private let size = 256

    private func render(_ json: String) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    /// A white bar (x 0.2..0.8, 0.3 canvas heights thick, centred) on black, wrapped in `wrapper` when given.
    private func barScene(_ wrapper: String?, extraInk: String = "") -> String {
        let bar = """
        {"type":"Line","id":"bar","props":{"color":"#ffffff","thickness":0.3,"capStart":"square","capEnd":"square",
          "pointA":{"x":0.2,"y":0.5},"pointB":{"x":0.8,"y":0.5}}}\(extraInk)
        """
        // `wrapper` is the node head after `"type":"`, for example `Distress","id":"d","props":{…}`.
        let ink = wrapper.map { #"{"type":"\#($0),"children":[\#(bar)]}"# } ?? #"{"type":"Group","id":"ink","children":[\#(bar)]}"#
        return """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},"root":{"type":"Group","id":"g","children":[
          {"type":"SolidColor","id":"k","props":{"color":"#000000"}},\(ink)]}}
        """
    }

    /// Fraction of pixels in a window whose red differs by more than 0.5 between two frames.
    private func changed(_ a: FrameReadback, _ b: FrameReadback, x: Range<Int>, y: Range<Int>) -> Double {
        var n = 0
        for row in y { for col in x where abs(a.pixels[row * size + col].x - b.pixels[row * size + col].x) > 0.5 { n += 1 } }
        return Double(n) / Double(x.count * y.count)
    }

    private func inkCount(_ f: FrameReadback, x: Range<Int>, y: Range<Int>) -> Int {
        var n = 0
        for row in y { for col in x where f.pixels[row * size + col].x > 0.5 { n += 1 } }
        return n
    }

    /// Linear grey back to its encoded value (the density a GradientMap reads).
    private func encoded(_ v: Float) -> Float { v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055 }

    // MARK: Distress

    func testDistressWearsOnlyNearItsPoint() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let clean = try render(barScene(nil))
        let off = try render(barScene(#"Distress","id":"d","props":{"amount":0}"#))
        XCTAssertEqual(changed(clean, off, x: 0..<size, y: 0..<size), 0, accuracy: 1e-4, "amount 0 and no points draws the layer as it is")
        // One point at the bar's top-left edge: the edge there breaks up; the top-right edge stays clean.
        let worn = try render(barScene(#"Distress","id":"d","props":{"seed":2,"points":[{"x":0.3,"y":0.35,"reach":0.08,"amount":1,"depth":8,"grain":2,"holes":0.5}]}"#))
        XCTAssertGreaterThan(changed(clean, worn, x: 60..<95, y: 80..<100), 0.04)
        XCTAssertLessThan(changed(clean, worn, x: 165..<195, y: 80..<100), 0.01)
    }

    func testDistressThrowSpraysOneWay() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Throw 20 px at 90° (up): specks land above the top edge (row ~90), not below the bottom edge (row ~166).
        let f = try render(barScene(#"Distress","id":"d","props":{"amount":1,"depth":4,"grain":2,"throw":20,"angle":90,"seed":4}"#))
        let above = inkCount(f, x: 60..<196, y: 72..<85)
        let below = inkCount(f, x: 60..<196, y: 172..<185)
        XCTAssertGreaterThan(above, 40)
        XCTAssertGreaterThan(above, below * 4)
    }

    // MARK: FocusPeak

    private func peakScene(_ props: String, extraInk: String = "") -> String {
        """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},"root":{"type":"FocusPeak","id":"p","props":{\(props)},"children":[
          {"type":"Group","id":"g","children":[{"type":"SolidColor","id":"k","props":{"color":"#000000"}},
            {"type":"Line","id":"bar","props":{"color":"#ffffff","thickness":0.3,"capStart":"square","capEnd":"square",
              "pointA":{"x":0.2,"y":0.5},"pointB":{"x":0.8,"y":0.5}}}\(extraInk)]}]}}
        """
    }

    func testPeakIsABandOutsideTheEdgeAndFillsHoles() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A small black dot inside the bar: a hole the blur fills, so the peak lights it.
        let hole = ##",{"type":"Line","id":"hole","props":{"color":"#000000","thickness":0.03,"capStart":"round","capEnd":"round","pointA":{"x":0.5,"y":0.5},"pointB":{"x":0.501,"y":0.5}}}"##
        let f = try render(peakScene(#""amount":1,"radius":8,"level":0.3,"gain":3"#, extraInk: hole))
        let d = { (x: Int, y: Int) in self.encoded(f.pixels[y * self.size + x].x) }
        XCTAssertGreaterThan(d(80, 86), 0.1, "a band just outside the top edge")
        XCTAssertLessThanOrEqual(d(80, 86), 0.31, "the band takes the level, not full ink")
        XCTAssertLessThan(d(80, 55), 0.01, "paper far from the edge stays empty")
        XCTAssertGreaterThan(d(80, 128), 0.99, "the ink stays full")
        XCTAssertGreaterThan(d(128, 128), 0.2, "the hole is lit")
    }

    func testNegativePointRemovesThePeak() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let f = try render(peakScene(#""amount":1,"radius":8,"level":0.3,"gain":3,"points":[{"x":0.5,"y":0.5,"reach":0.6,"amount":-1}]"#))
        XCTAssertLessThan(encoded(f.pixels[86 * size + 128].x), 0.03)
    }

    func testPeakShiftLeansTheBand() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // dy -3 (up): the band above the top edge (row ~90) is denser than the band under the bottom edge (row ~166).
        let f = try render(peakScene(#""amount":1,"radius":8,"level":0.3,"gain":3,"dy":-3"#))
        XCTAssertGreaterThan(encoded(f.pixels[84 * size + 128].x), encoded(f.pixels[172 * size + 128].x) + 0.05)
    }

    // MARK: Bleed

    private func bleedScene(_ props: String) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},"root":{"type":"Bleed","id":"b","props":{\(props)},"children":[
          {"type":"Group","id":"g","children":[{"type":"SolidColor","id":"k","props":{"color":"#000000"}},
            {"type":"Line","id":"bar","props":{"color":"#ffffff","thickness":0.3,"capStart":"square","capEnd":"square",
              "pointA":{"x":0.2,"y":0.5},"pointB":{"x":0.8,"y":0.5}}}]}]}}
        """
    }

    func testBleedSettlesAtTheLevel() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // core 0: the bar and the ink that bled out of it both hold the level (orange), not full ink.
        let f = try render(bleedScene(#""points":[{"x":0.5,"y":0.5,"reach":2,"radius":20,"level":0.3,"gain":6,"core":0}]"#))
        let d = { (x: Int, y: Int) in self.encoded(f.pixels[y * self.size + x].x) }
        XCTAssertEqual(d(128, 128), 0.3, accuracy: 0.02, "the ink settles at the level")
        XCTAssertGreaterThan(d(128, 84), 0.18, "thin bled ink just past the edge is already most of the level")
        XCTAssertLessThan(d(128, 30), 0.02, "the paper far away stays empty")
        // core 1: the ink stays dark on top of the bleed.
        let k = try render(bleedScene(#""points":[{"x":0.5,"y":0.5,"reach":2,"radius":20,"level":0.3,"gain":6,"core":1}]"#))
        XCTAssertGreaterThan(encoded(k.pixels[128 * size + 128].x), 0.9)
    }

    func testBleedDragRunsOneWayAndStaysLocal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A point on the bar's bottom edge (row ~166) at its left half. With dy 40 (down) the ink 20 px under the
        // edge is denser than with no drag; the bar far from the point keeps full ink.
        func scene(_ dy: Int) -> String {
            bleedScene(#""points":[{"x":0.3,"y":0.65,"reach":0.12,"radius":8,"level":0.3,"gain":6,"core":0.5,"dy":\#(dy)}]"#)
        }
        let dragged = try render(scene(40)), still = try render(scene(0))
        let below = 186 * size + 77
        XCTAssertGreaterThan(encoded(dragged.pixels[below].x), encoded(still.pixels[below].x) + 0.05, "the bleed runs down")
        XCTAssertGreaterThan(encoded(dragged.pixels[128 * size + 190].x), 0.99, "the bar far from the point keeps full ink")
    }

    func testBleedCoreFadesAlongTheDrag() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A downward drag with coreFade 1: the bar keeps dark ink near its top edge and turns to the level near
        // its bottom edge, where the drip runs.
        let f = try render(bleedScene(#""points":[{"x":0.5,"y":0.5,"reach":0.3,"radius":8,"level":0.3,"gain":6,"core":1,"coreFade":1,"dy":30}]"#))
        let top = encoded(f.pixels[96 * size + 128].x), bottom = encoded(f.pixels[160 * size + 128].x)
        XCTAssertGreaterThan(top, 0.6)
        XCTAssertLessThan(bottom, top - 0.25)
    }

    func testBleedSharpCoreKeepsDetail() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A small hole in the bar: a blurred core (coreBlur 1) fills it in; a sharp core (coreBlur 0) keeps it
        // open, so worn ink stays worn inside a bleed.
        let hole = ##",{"type":"Line","id":"hole","props":{"color":"#000000","thickness":0.03,"capStart":"round","capEnd":"round","pointA":{"x":0.5,"y":0.5},"pointB":{"x":0.501,"y":0.5}}}"##
        func scene(_ coreBlur: Int) -> String {
            bleedScene(#""points":[{"x":0.5,"y":0.5,"reach":2,"radius":20,"level":0.3,"gain":6,"core":1,"coreBlur":\#(coreBlur)}]"#)
                .replacingOccurrences(of: #""pointB":{"x":0.8,"y":0.5}}}"#, with: #""pointB":{"x":0.8,"y":0.5}}}"# + hole)
        }
        let blurred = try render(scene(1)), sharp = try render(scene(0))
        let centre = 128 * size + 128
        XCTAssertGreaterThan(encoded(blurred.pixels[centre].x), encoded(sharp.pixels[centre].x) + 0.2)
    }

    // MARK: Smudge blending

    func testOverlappingSmudgePointsHaveNoSeam() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Two points with different blur overlap along the bar. Along its top edge the softness must change
        // gradually: no step between neighbouring columns larger than a few times the average step.
        let json = barScene(#"Smudge","id":"s","props":{"points":[{"x":0.35,"y":0.5,"reach":0.2,"blur":4,"keep":0,"stainAmount":0,"spread":0,"core":0},{"x":0.65,"y":0.5,"reach":0.2,"blur":24,"keep":0,"stainAmount":0,"spread":0,"core":0}]}"#)
        let f = try render(json)
        let edge = (70..<186).map { col in (80..<100).map { f.pixels[$0 * size + col].x }.reduce(0, +) }
        let steps = zip(edge.dropFirst(), edge).map { abs($0 - $1) }
        let mean = steps.reduce(0, +) / Float(steps.count)
        XCTAssertLessThan(steps.max() ?? 0, max(mean * 6, 0.3))
    }
}
