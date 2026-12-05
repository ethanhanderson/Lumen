import Metal
import XCTest
@testable import LumenEngine

/// Native TextTexture: ink offset, edge noise, and fill texture inside an alpha layer.
final class TextTextureTests: XCTestCase {
    /// Black canvas with a white horizontal line (a stand-in for a glyph stroke) under a TextTexture.
    private func scene(_ props: String?, size: Int = 128, thickness: Double = 0.04) -> String {
        let line = """
        {"type":"Line","id":"line","props":{"color":"#ffffff","thickness":\(thickness),"capStart":"square","capEnd":"square",
          "pointA":{"x":0.1,"y":0.5},"pointB":{"x":0.9,"y":0.5}}}
        """
        let layer = props.map { #"{"type":"TextTexture","id":"ink","props":{\#($0)},"children":[\#(line)]}"# } ?? line
        return """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},
         "root":{"type":"Group","id":"plate","children":[
           {"type":"SolidColor","id":"black","props":{"color":"#000000"}},\(layer)]}}
        """
    }

    private let clean = #""weight":0,"roughness":0,"softness":0,"spread":0,"bleed":0,"feather":0,"grain":0,"dropout":0,"animated":false"#

    private func render(_ json: String, size: Int) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    /// Red channel down the column at x = 0.5.
    private func column(_ frame: FrameReadback) -> [Float] {
        (0..<frame.height).map { frame.pixels[$0 * frame.width + frame.width / 2].x }
    }

    /// Rows whose red is above one half: the stroke's thickness in pixels.
    private func thickness(_ frame: FrameReadback) -> Int {
        column(frame).filter { $0 > 0.5 }.count
    }

    func testCleanSettingsPassTheLayerThrough() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let plain = column(try render(scene(nil), size: 128))
        let textured = column(try render(scene(clean), size: 128))
        for (a, b) in zip(plain, textured) {
            XCTAssertEqual(a, b, accuracy: 0.02)
        }
    }

    func testWeightGrowsAndThinsTheStroke() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let base = thickness(try render(scene(clean), size: 128))
        let grown = thickness(try render(scene(clean.replacingOccurrences(of: #""weight":0"#, with: #""weight":3"#)), size: 128))
        let thinned = thickness(try render(scene(clean.replacingOccurrences(of: #""weight":0"#, with: #""weight":-1"#)), size: 128))
        XCTAssertEqual(grown - base, 6, accuracy: 1, "3 px on each side")
        XCTAssertEqual(base - thinned, 2, accuracy: 1, "1 px off each side")
    }

    func testWeightKeepsAHairline() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A 1 px hairline grows evenly instead of fading, as a blur-and-threshold swell would make it.
        let props = clean.replacingOccurrences(of: #""weight":0"#, with: #""weight":2"#)
        let hairline = thickness(try render(scene(props, thickness: 1.0 / 128), size: 128))
        XCTAssertGreaterThanOrEqual(hairline, 4)
    }

    func testWeightDoesNotDependOnRenderSize() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let props = clean.replacingOccurrences(of: #""weight":0"#, with: #""weight":3"#)
        let small = thickness(try render(scene(props), size: 128))
        let large = thickness(try render(scene(props), size: 256))
        XCTAssertEqual(Double(large), Double(small) * 2, accuracy: 2)
    }

    func testGreyGrainAndMottle() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        func strokeRows(_ frame: FrameReadback) -> [SIMD4<Float>] {
            (60...67).flatMap { y in (20...108).map { frame.pixels[y * frame.width + $0] } }
        }
        let grey = clean.replacingOccurrences(of: #""grain":0"#, with: ##""grain":0.8,"grainSmooth":1,"grainChroma":0,"grainColor":"#808080""##)
        for pixel in strokeRows(try render(scene(grey, thickness: 0.1), size: 128)) {
            XCTAssertEqual(pixel.x, pixel.y, accuracy: 2e-3, "grainChroma 0 keeps the grain grey")
            XCTAssertEqual(pixel.y, pixel.z, accuracy: 2e-3)
        }
        let flat = strokeRows(try render(scene(clean, thickness: 0.1), size: 128)).map(\.x).reduce(0, +)
        let mottled = clean.replacingOccurrences(of: #""dropout":0"#, with: #""dropout":0,"mottle":0.5,"mottleScale":3"#)
        let thinned = strokeRows(try render(scene(mottled, thickness: 0.1), size: 128)).map(\.x).reduce(0, +)
        XCTAssertLessThan(thinned, flat * 0.95, "mottle thins the ink")
    }

    func testFieldStepOnlyWhenTheEdgeChanges() throws {
        func fieldSteps(_ props: String) throws -> Int {
            let ir = try SceneComposer.compose(try SceneDocument.decode(json: Data(scene(props).utf8)))
            return ir.steps.filter { if case .inkField = $0 { return true } else { return false } }.count
        }
        XCTAssertEqual(try fieldSteps(clean), 0)
        XCTAssertEqual(try fieldSteps(clean.replacingOccurrences(of: #""weight":0"#, with: #""weight":2"#)), 1)
        XCTAssertEqual(try fieldSteps(clean.replacingOccurrences(of: #""spread":0"#, with: #""spread":2"#)), 1)
    }

    /// Lit pixels (red > 0.3) in columns [x0, x1) of the whole frame.
    private func litCount(_ frame: FrameReadback, _ x0: Int, _ x1: Int) -> Int {
        (0..<frame.height).reduce(0) { n, y in n + (x0..<x1).filter { frame.pixels[y * frame.width + $0].x > 0.3 }.count }
    }

    func testSpatterFliesOneWayFromTheInk() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Droplets thrown to the right (cone 0) land past the bar's right end (x 0.9) and never past its left end.
        let props = clean + #","spatter":1,"spatterReach":24,"spatterSize":3,"spatterAngle":0,"spatterCone":0"#
        let frame = try render(scene(props, thickness: 0.1), size: 128)
        XCTAssertGreaterThan(litCount(frame, 117, 128), 3, "droplets right of the bar")
        XCTAssertEqual(litCount(frame, 0, 11), 0, "none left of the bar")
        XCTAssertEqual(litCount(try render(scene(clean, thickness: 0.1), size: 128), 117, 128), 0)
        // Patches keep the distress to parts of the text: a high level leaves fewer droplets.
        let patchy = try render(scene(props + #","patches":0.8,"patchScale":20"#, thickness: 0.1), size: 128)
        XCTAssertLessThan(litCount(patchy, 117, 128), litCount(frame, 117, 128))
    }

    func testDissolveBreaksOnlyTheEdge() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A 38 px bar with dissolve 1 and an 8 px depth: holes near its top edge, solid ink at its centre row.
        let props = clean + #","dissolve":1,"spatterReach":8,"spatterSize":3"#
        let frame = try render(scene(props, thickness: 0.3), size: 128)
        func rowMean(_ y: Int) -> Float { (20...108).map { frame.pixels[y * 128 + $0].x }.reduce(0, +) / 89 }
        XCTAssertGreaterThan(rowMean(64), 0.97, "the centre stays solid")
        // The edge is at y 44.8; rows 45...49 lie within 5 px inside it.
        XCTAssertLessThan((45...49).map(rowMean).reduce(0, +) / 5, 0.9, "holes near the edge")
        // A hole keeps a fifth of the ink (a thin stain, not bare paper).
        let floor = (46...49).flatMap { y in (20...108).map { frame.pixels[y * 128 + $0].x } }.min() ?? 0
        XCTAssertGreaterThan(floor, 0.15)
    }

    func testToothVariesTheInkEvenlyWithoutHoles() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A 38 px bar of white ink: without tooth the centre rows are flat; with tooth they vary a few percent around the
        // same mean and never fall to a hole; toothAlpha thins the ink a little on average.
        func inside(_ props: String) throws -> [Float] {
            let frame = try render(scene(props, thickness: 0.3), size: 128)
            return (56...72).flatMap { y in (20...108).map { frame.pixels[y * 128 + $0].x } }
        }
        func stats(_ v: [Float]) -> (mean: Float, std: Float, low: Float) {
            let mean = v.reduce(0, +) / Float(v.count)
            let variance = v.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(v.count)
            return (mean, variance.squareRoot(), v.min() ?? 0)
        }
        let flat = stats(try inside(clean))
        XCTAssertEqual(flat.std, 0, accuracy: 1e-4)
        let toothed = stats(try inside(clean + #","tooth":1,"toothSize":1"#))
        // White ink clips at 1, so the noise can only darken it here: the mean falls by about half the spread.
        XCTAssertEqual(toothed.mean, flat.mean, accuracy: 0.06)
        XCTAssertGreaterThan(toothed.std, 0.01, "visible variation")
        XCTAssertLessThan(toothed.std, 0.08, "an even tooth, not blotches")
        XCTAssertGreaterThan(toothed.low, 0.6, "no holes")
        let thin = stats(try inside(clean + #","tooth":0,"toothAlpha":0.3"#))
        XCTAssertLessThan(thin.mean, flat.mean - 0.05, "toothAlpha thins the ink")
        XCTAssertGreaterThan(thin.std, 0.01)
    }
}
