import Metal
import XCTest
@testable import LumenEngine

/// Native Halation (halo, echoes) and WaveWarp (transverse wave displacement).
final class HalationWaveWarpTests: XCTestCase {
    /// Black canvas with a white horizontal line through the middle, wrapped in `wrapper`.
    private func scene(_ type: String, _ props: String, size: Int = 128, thickness: Double = 0.04) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},
         "root":{"type":"\(type)","id":"fx","props":{\(props)},"children":[
          {"type":"Group","id":"plate","children":[
            {"type":"SolidColor","id":"black","props":{"color":"#000000"}},
            {"type":"Line","id":"line","props":{"color":"#ffffff","thickness":\(thickness),"capStart":"square","capEnd":"square",
              "pointA":{"x":-0.5,"y":0.5},"pointB":{"x":1.5,"y":0.5}}}]}]}}
        """
    }

    private func render(_ json: String, size: Int) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    private func red(_ frame: FrameReadback, x: Int, y: Int) -> Float { frame.pixels[y * frame.width + x].x }

    // MARK: Halation

    /// Black canvas, then a Halation that wraps only the white line (the light), as a glow is used.
    private func haloScene(_ props: String, size: Int = 128, thickness: Double = 0.04) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},
         "root":{"type":"Group","id":"plate","children":[
          {"type":"SolidColor","id":"black","props":{"color":"#000000"}},
          {"type":"Halation","id":"fx","props":{\(props)},"children":[
            {"type":"Line","id":"line","props":{"color":"#ffffff","thickness":\(thickness),"capStart":"square","capEnd":"square",
              "pointA":{"x":-0.5,"y":0.5},"pointB":{"x":1.5,"y":0.5}}}]}]}}
        """
    }

    func testHalationOffPassesThrough() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let frame = try render(haloScene(#""intensity":0,"softness":0.01"#), size: 128)
        XCTAssertEqual(red(frame, x: 64, y: 50), 0, accuracy: 1e-3)
        XCTAssertGreaterThan(red(frame, x: 64, y: 64), 0.9)
    }

    func testGlowFallsOffExponentiallyAndKeepsItsHue() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // White line 10 px thick (edge at y = 59), glow e-fold 10 px, no tail, orange glow.
        let props = ##""intensity":1,"size":10,"tail":0,"softness":0.01,"color":"#ff9252""##
        let frame = try render(haloScene(props, size: 256, thickness: 10.0 / 256), size: 256)
        let edge = 128 - 5
        func glow(_ d: Int) -> SIMD4<Float> { frame.pixels[(edge - d) * frame.width + 128] }
        // Over black, red = s (the glow red is 1): s = 1 - exp(-f), f = exp(-d / 10). Invert to f and check
        // one e-fold per 10 px.
        func f(_ d: Int) -> Float { -log(1 - glow(d).x) }
        XCTAssertEqual(f(30) / f(20), exp(-1), accuracy: 0.08)
        XCTAssertEqual(f(40) / f(30), exp(-1), accuracy: 0.1)
        // Same hue at every distance: the red/green ratio holds.
        let near = glow(10), far = glow(40)
        XCTAssertEqual(near.y / near.x, far.y / far.x, accuracy: 0.03)
        // Behind: the core keeps its own white.
        let core = frame.pixels[128 * frame.width + 128]
        XCTAssertEqual(core.x, core.z, accuracy: 0.02)
    }

    func testEchoesTrailOneWay() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Echo angle 270 points down the screen: ghost copies appear below the line, not above.
        let props = #""intensity":0.0001,"softness":0.01,"echoes":3,"echoSpacing":8,"echoAngle":270,"echoDecay":0.9,"echoCore":1,"echoGlow":0"#
        let frame = try render(haloScene(props), size: 128)
        let below = red(frame, x: 64, y: 64 + 8)
        let above = red(frame, x: 64, y: 64 - 8)
        XCTAssertGreaterThan(below, 0.05)
        XCTAssertGreaterThan(below, above * 4)
    }

    /// Black canvas, then a Halation around one white bar from a to b (uv) of the given thickness.
    private func barScene(_ props: String, a: (Double, Double), b: (Double, Double), thickness: Double) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":128,"height":128},
         "root":{"type":"Group","id":"plate","children":[
          {"type":"SolidColor","id":"black","props":{"color":"#000000"}},
          {"type":"Halation","id":"fx","props":{\(props)},"children":[
            {"type":"Line","id":"bar","props":{"color":"#ffffff","thickness":\(thickness),"capStart":"square","capEnd":"square",
              "pointA":{"x":\(a.0),"y":\(a.1)},"pointB":{"x":\(b.0),"y":\(b.1)}}}]}]}}
        """
    }

    func testEdgeStreakTrailsFromTheStemOnOneSide() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A vertical bar (x 0.55..0.65), streak toward the left (180°): light trails to its left, not its right,
        // and falls off with distance.
        let props = #""intensity":0,"softness":1,"streak":{"source":"edges","amount":1,"length":10,"angle":180,"balance":1,"spread":1,"tint":0}"#
        let frame = try render(barScene(props, a: (0.6, 0.1), b: (0.6, 0.9), thickness: 0.1), size: 128)
        let near = red(frame, x: 64 - 6, y: 64), far = red(frame, x: 64 - 30, y: 64), right = red(frame, x: 90, y: 64)
        XCTAssertGreaterThan(near, 0.1)
        XCTAssertGreaterThan(near, far * 3)
        XCTAssertLessThan(right, 0.01)
    }

    func testEdgeStreakIgnoresStrokesAlongTheStreak() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A long horizontal bar and a streak tilted 15° off its length. The area source smears a sheet of light
        // off the bar's long side; the edge source (focus 4) only emits from edges that face the streak.
        func below(_ source: String) throws -> Float {
            let props = #""intensity":0,"softness":1,"streak":{"source":"\#(source)","edgeFocus":4,"amount":1,"length":16,"angle":195,"balance":1,"spread":1,"tint":0}"#
            let frame = try render(barScene(props, a: (0.1, 0.4), b: (0.9, 0.4), thickness: 0.08), size: 128)
            // Find the bar's bottom edge in column 64 (Line points are y-up), then read 6 px below it: the side the
            // streak (down-left) falls on.
            let bottom = (0..<128).last { red(frame, x: 64, y: $0) > 0.9 } ?? 64
            return red(frame, x: 64, y: min(bottom + 6, 127))
        }
        let area = try below("area"), edges = try below("edges")
        XCTAssertGreaterThan(area, 0.05)
        XCTAssertLessThan(edges, area * 0.35)
    }

    func testExtrudeStacksLightBehindTheLetterOneWay() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A vertical bar, extrude toward the left (180°): solid copies trail left, fading; nothing on the right;
        // near the bar the copy keeps the light's colour (tint 1 length), further out it turns to the glow colour.
        let props = ##""intensity":0,"softness":0.5,"color":"#ff0000","streak":{"mode":"extrude","amount":1,"length":12,"angle":180,"spread":0.5,"tint":1}"##
        let frame = try render(barScene(props, a: (0.6, 0.1), b: (0.6, 0.9), thickness: 0.1), size: 128)
        let left = (0..<128).first { red(frame, x: $0, y: 64) > 0.5 } ?? 128
        let near = frame.pixels[64 * 128 + 64 - 3], far = frame.pixels[64 * 128 + 64 - 24]
        XCTAssertGreaterThan(near.x, 0.4)
        XCTAssertGreaterThan(near.y, 0.2, "near the letter the copy is still the light's own (white) colour")
        XCTAssertLessThan(far.y, far.x * 0.5, "further out it takes the red glow colour")
        XCTAssertLessThan(red(frame, x: 100, y: 64), 0.01)
        XCTAssertLessThan(left, 64)
    }

    func testGlowOffsetShiftsTheGlow() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Offset 8 px toward 0° (right): more glow right of the bar than left of it.
        let props = #""intensity":1,"size":6,"softness":0.5,"glowOffset":{"distance":8,"angle":0}"#
        let frame = try render(barScene(props, a: (0.5, 0.1), b: (0.5, 0.9), thickness: 0.06), size: 128)
        XCTAssertGreaterThan(red(frame, x: 64 + 12, y: 64), red(frame, x: 64 - 12, y: 64) * 2)
    }

    func testFaintAlphaIsNotAGlowSource() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A layer at 4% coverage everywhere never crosses 0.5, so it has no edge and casts no glow. The seed test
        // used to accept any alpha between 0.02 and 0.98 as an edge and lit the whole canvas.
        let json = """
        {"schemaVersion":1,"canvas":{"width":64,"height":64},"root":{"type":"Group","id":"g","children":[
          {"type":"SolidColor","id":"bg","props":{"color":"#000000"}},
          {"type":"Halation","id":"h","props":{"intensity":1,"size":10,"softness":0.5},"children":[
            {"type":"Group","id":"faint","props":{"opacity":0.04},"children":[{"type":"SolidColor","id":"w","props":{"color":"#ffffff"}}]}]}]}}
        """
        let frame = try render(json, size: 64)
        XCTAssertLessThan(red(frame, x: 32, y: 32), 0.05)
    }

    // MARK: Warp

    func testWarpNoneWithIdentityPassesThrough() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let props = #""style":"none","bend":0,"center":{"x":0.5,"y":0.5},"width":1,"height":1"#
        let frame = try render(scene("Warp", props), size: 128)
        XCTAssertGreaterThan(red(frame, x: 64, y: 63), 0.9)
        XCTAssertEqual(red(frame, x: 64, y: 50), 0, accuracy: 1e-3)
    }

    func testWarpArchLiftsTheMiddle() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Arch, bend 0.5 in a box 0.2 high: the middle rises by 0.5 x 0.75 x half the box = 3.75% of the
        // canvas (about 5 px of 128); the ends of the box stay put.
        let props = #""style":"arch","bend":0.5,"center":{"x":0.5,"y":0.5},"width":0.8,"height":0.2"#
        let frame = try render(scene("Warp", props, thickness: 0.02), size: 128)
        XCTAssertEqual(Double(63 - lineRow(frame, x: 64)), 4.8, accuracy: 1.5)
        XCTAssertEqual(lineRow(frame, x: 14), 63, accuracy: 1)
    }

    func testWarpStretchAndSkew() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Stretch 2 doubles the line's thickness; skew alone leaves a horizontal line where it is.
        func thickness(_ props: String) throws -> Int {
            let frame = try render(scene("Warp", props, thickness: 0.04), size: 128)
            return (0..<128).filter { red(frame, x: 64, y: $0) > 0.5 }.count
        }
        let base = #""style":"none","center":{"x":0.5,"y":0.5},"width":1,"height":1"#
        let plain = try thickness(base)
        XCTAssertEqual(Double(try thickness(base + #","stretch":2"#)), Double(plain * 2), accuracy: 2)
        XCTAssertEqual(Double(try thickness(base + #","skew":30"#)), Double(plain), accuracy: 1)
    }

    // MARK: WaveWarp

    /// Row of the brightest pixel in column x.
    private func lineRow(_ frame: FrameReadback, x: Int) -> Int {
        (0..<frame.height).max { red(frame, x: x, y: $0) < red(frame, x: x, y: $1) } ?? 0
    }

    func testWaveWarpZeroAmplitudePassesThrough() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let frame = try render(scene("WaveWarp", #""amplitude":0"#), size: 128)
        for x in stride(from: 0, to: 128, by: 16) { XCTAssertEqual(lineRow(frame, x: x), 63, accuracy: 1) }
    }

    func testWaveWarpBendsAcrossTheTravelDirection() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Travel along x (direction 0): the horizontal line moves up and down by up to 8 px, period 64 px.
        let json = scene("WaveWarp", #""amplitude":8,"wavelength":64,"direction":0"#, thickness: 0.02)
        let frame = try render(json, size: 128)
        let rows = (0..<128).map { lineRow(frame, x: $0) }
        XCTAssertEqual(Double(rows.max()! - rows.min()!), 16, accuracy: 2, "peak to peak = 2 x amplitude")
        // Same picture at 2x: the swing doubles in render pixels.
        let large = try render(json, size: 256)
        let largeRows = (0..<256).map { lineRow(large, x: $0) }
        XCTAssertEqual(Double(largeRows.max()! - largeRows.min()!), 32, accuracy: 3)
    }
}
