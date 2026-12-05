import Metal
import XCTest
@testable import LumenEngine

/// Native GradientMap (luminance → colour stops) and Defocus (variable blur with spots).
final class GradientMapDefocusTests: XCTestCase {
    private func render(_ json: String, size: Int) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    private func mapScene(_ grey: String, _ stops: String, space: String = "srgb") -> String {
        """
        {"schemaVersion":1,"canvas":{"width":16,"height":16},"root":{"type":"GradientMap","id":"m",
          "props":{"space":"\(space)","stops":\(stops)},"children":[{"type":"SolidColor","id":"c","props":{"color":"\(grey)"}}]}}
        """
    }

    func testEndsAndMidpoint() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let stops = ##"[{"position":0,"color":"#ff0000"},{"position":1,"color":"#0000ff"}]"##
        let black = try render(mapScene("#000000", stops), size: 16).pixels[8 * 16 + 8]
        let white = try render(mapScene("#ffffff", stops), size: 16).pixels[8 * 16 + 8]
        XCTAssertGreaterThan(black.x, 0.8); XCTAssertLessThan(black.z, 0.05)
        XCTAssertGreaterThan(white.z, 0.8); XCTAssertLessThan(white.x, 0.05)
        // Black → white in sRGB space is the identity on a grey: #808080 comes back as itself (linear ~0.216).
        let identity = ##"[{"position":0,"color":"#000000"},{"position":1,"color":"#ffffff"}]"##
        let mid = try render(mapScene("#808080", identity), size: 16).pixels[8 * 16 + 8]
        XCTAssertEqual(mid.x, 0.216, accuracy: 0.01)
        XCTAssertEqual(mid.x, mid.z, accuracy: 0.005)
    }

    func testStopsAreSortedAndAHeldRangeStaysFlat() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Unsorted stops, and a dead zone 0..0.2 held at green: a dark grey stays pure green.
        let stops = ##"[{"position":1,"color":"#ffffff"},{"position":0.2,"color":"#00ff00"},{"position":0,"color":"#00ff00"}]"##
        // sRGB green in the linear Display P3 working space is (0.1775, 0.9668, 0.0724).
        let p = try render(mapScene("#202020", stops), size: 16).pixels[8 * 16 + 8]
        XCTAssertEqual(p.x, 0.1775, accuracy: 0.01); XCTAssertEqual(p.y, 0.9668, accuracy: 0.01); XCTAssertEqual(p.z, 0.0724, accuracy: 0.01)
    }

    func testDensityNoiseDithersEdgesOnly() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let stops = ##"[{"position":0,"color":"#000000"},{"position":1,"color":"#ffffff"}]"##
        func spread(_ grey: String, _ extra: String) throws -> Float {
            let json = mapScene(grey, stops).replacingOccurrences(of: #""space":"srgb""#, with: #""space":"srgb",\#(extra)"#)
            let px = try render(json, size: 16).pixels.map(\.x)
            return (px.max() ?? 0) - (px.min() ?? 0)
        }
        // Mid grey breaks into specks; black, white and a value under the floor stay flat.
        XCTAssertGreaterThan(try spread("#808080", #""noise":0.3,"noiseClump":0"#), 0.1)
        XCTAssertLessThan(try spread("#000000", #""noise":0.3"#), 1e-4)
        XCTAssertLessThan(try spread("#ffffff", #""noise":0.3"#), 1e-4)
        XCTAssertLessThan(try spread("#202020", #""noise":0.3,"noiseFloor":0.4"#), 1e-4)
    }

    // MARK: Defocus

    private func barScene(_ defocus: String) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":128,"height":128},"root":{"type":"Defocus","id":"d","props":{\(defocus)},"children":[
          {"type":"Group","id":"g","children":[{"type":"SolidColor","id":"k","props":{"color":"#000000"}},
            {"type":"Line","id":"l","props":{"color":"#ffffff","thickness":0.04,"capStart":"square","capEnd":"square",
              "pointA":{"x":-0.5,"y":0.5},"pointB":{"x":1.5,"y":0.5}}}]}]}}
        """
    }

    /// Rows across the bar (column x) whose red is between 0.05 and 0.95: the soft width of the edge.
    private func softRows(_ f: FrameReadback, x: Int) -> Int {
        (0..<128).filter { let v = f.pixels[$0 * 128 + x].x; return v > 0.05 && v < 0.95 }.count
    }

    func testRadiusRampsAndSpotsAreLocal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Ramp 0 at the left to 10 px at the right: the right is softer than the left.
        let ramp = try render(barScene(#""radius":0,"toRadius":10,"from":{"x":0,"y":0.5},"to":{"x":1,"y":0.5}"#), size: 128)
        XCTAssertGreaterThan(softRows(ramp, x: 120), softRows(ramp, x: 8) + 4)
        // One spot at the centre: soft there, sharp at the ends.
        let spot = try render(barScene(#""radius":0,"toRadius":0,"spots":[{"x":0.5,"y":0.5,"radius":10,"reach":0.1}]"#), size: 128)
        XCTAssertGreaterThan(softRows(spot, x: 64), 6)
        XCTAssertLessThanOrEqual(softRows(spot, x: 4), 2)
    }

    func testThinStrokesBlurWithoutCopies() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A 2 px line blurred by 20 px must give a smooth single hump across it (no ripples from shifted copies).
        let json = barScene(#""radius":20,"toRadius":20"#).replacingOccurrences(of: #""thickness":0.04"#, with: #""thickness":0.016"#)
        let f = try render(json, size: 128)
        let column = (40..<88).map { y in (60..<68).map { f.pixels[y * 128 + $0].x }.reduce(0, +) / 8 }
        var turns = 0
        for i in 1..<(column.count - 1) where (column[i] - column[i - 1]) * (column[i + 1] - column[i]) < -1e-6 { turns += 1 }
        XCTAssertLessThanOrEqual(turns, 3, "one peak, allowing grain-free noise at the top")
    }

    // MARK: Smudge

    /// Green paper, then a Smudge over a black bar (x 0.45..0.65) with one point at the bar's left end.
    private func smudgeScene(_ point: String) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":256,"height":256},"root":{"type":"Group","id":"g","children":[
          {"type":"SolidColor","id":"paper","props":{"color":"#00ff00"}},
          {"type":"Smudge","id":"s","props":{"points":[{\(point)}]},"children":[
            {"type":"Line","id":"l","props":{"color":"#000000","thickness":0.2,"capStart":"square","capEnd":"square",
              "pointA":{"x":0.45,"y":0.5},"pointB":{"x":0.65,"y":0.5}}}]}]}}
        """
    }

    func testSmudgeDragsAStainOneWay() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Drag 40 px left with a red stain: red appears left of the bar, the paper right of it stays green.
        let f = try render(smudgeScene(##""x":0.45,"y":0.5,"reach":0.2,"blur":10,"dx":-40,"stain":"#ff0000","stainDeep":"#400000","keep":1,"spread":2,"core":0.6"##), size: 256)
        let left = f.pixels[128 * 256 + 100], right = f.pixels[128 * 256 + 190]
        XCTAssertGreaterThan(left.x, left.y * 2, "a red stain left of the bar")
        XCTAssertGreaterThan(right.y, 0.8, "untouched paper on the right")
    }

    func testStainFollowsTone() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Inside the core the black ink takes the deep colour (dark ink → dark stain), not the bright one.
        let f = try render(smudgeScene(##""x":0.5,"y":0.5,"reach":0.3,"blur":0,"dx":0,"stain":"#ff0000","stainDeep":"#0000ff","keep":1,"spread":0,"core":0.9"##), size: 256)
        let ink = f.pixels[128 * 256 + 128]
        XCTAssertGreaterThan(ink.z, ink.x * 3, "black ink stained with the deep (blue) colour")
    }

    func testKeepLiftsTheLetter() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // keep 1 leaves the black bar black at the centre; keep 0 lifts its ink, so the paper shows through.
        func centre(_ keep: Double) throws -> SIMD4<Float> {
            try render(smudgeScene(##""x":0.55,"y":0.5,"reach":0.1,"blur":30,"dx":0,"stainAmount":0,"keep":\##(keep),"spread":0,"core":0"##), size: 256).pixels[128 * 256 + 141]
        }
        XCTAssertLessThan(try centre(1).y, 0.05)
        XCTAssertGreaterThan(try centre(0).y, 0.1)
    }

    func testSmearSetsTheSmearStrength() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // On a white-on-black density layer, a thin smear (0.3) leaves a lighter cloud left of the bar than a full one.
        func cloud(_ smear: Double) throws -> Float {
            let json = """
            {"schemaVersion":1,"canvas":{"width":256,"height":256},"root":{"type":"Group","id":"g","children":[
              {"type":"SolidColor","id":"k","props":{"color":"#000000"}},
              {"type":"Smudge","id":"s","props":{"points":[{"x":0.45,"y":0.5,"reach":0.2,"blur":10,"dx":-40,"stainAmount":0,"keep":1,"spread":0,"smear":\(smear)}]},"children":[
                {"type":"Line","id":"l","props":{"color":"#ffffff","thickness":0.2,"capStart":"square","capEnd":"square",
                  "pointA":{"x":0.45,"y":0.5},"pointB":{"x":0.65,"y":0.5}}}]}]}}
            """
            return try render(json, size: 256).pixels[128 * 256 + 100].x
        }
        let full = try cloud(1), thin = try cloud(0.3)
        XCTAssertGreaterThan(full, 0.1)
        XCTAssertLessThan(thin, full * 0.5)
    }

    func testTrailWipesAStreakNotACopy() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Drag 60 px left with little blur. A moved copy leaves a gap of paper between the bar and the copy;
        // a trail fills that gap with ink.
        let point = ##""x":0.45,"y":0.5,"reach":0.5,"blur":2,"dx":-60,"stainAmount":0,"keep":1,"spread":0,"core":0"##
        let gap = 128 * 256 + 108   // 7 px left of the bar, inside the drag but outside the moved copy's body
        let copy = try render(smudgeScene(point), size: 256).pixels[gap]
        let trail = try render(smudgeScene(point + #","trail":1"#), size: 256).pixels[gap]
        XCTAssertLessThan(trail.y, copy.y - 0.2, "the trail darkens the gap the copy leaves open")
    }
}
