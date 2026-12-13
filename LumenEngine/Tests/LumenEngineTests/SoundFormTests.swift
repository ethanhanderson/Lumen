import Metal
import XCTest
@testable import LumenEngine

/// Native SoundForm: a gradient form shaped by the spectrum, over a child that it bends like glass.
final class SoundFormTests: XCTestCase {
    /// A dark grey canvas with a white vertical line at x = 0.5, wrapped in a SoundForm centred on the canvas.
    private func scene(_ props: String, type: String = "SoundForm") -> String {
        """
        {"schemaVersion":1,"canvas":{"width":128,"height":128},
         "root":{"type":"\(type)","id":"fx","props":{"center":{"x":0.5,"y":0.5},"width":0.5,"height":0.25,\(props)},"children":[
          {"type":"Group","id":"plate","children":[
            {"type":"SolidColor","id":"grey","props":{"color":"#202020"}},
            {"type":"Line","id":"line","props":{"color":"#ffffff","thickness":0.03,"capStart":"square","capEnd":"square",
              "pointA":{"x":0.5,"y":-0.5},"pointB":{"x":0.5,"y":1.5}}}]}]}}
        """
    }

    private func render(_ json: String, time: Double = 0, audio: AudioAnalysis? = nil) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        renderer.setAudioAnalysis(audio)
        renderer.setTime(time)
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 128, height: 128)))
    }

    /// Every band at `level` for 3 s.
    private func steady(_ level: Float) -> AudioAnalysis {
        let frames = 30
        return AudioAnalysis(frameRate: 10, bandCount: 4, duration: 3, levels: [Float](repeating: level, count: frames),
                             bands: [Float](repeating: level, count: frames * 4))
    }

    /// The topmost row (of the centre column) that the form covers: the first row from the top whose colour is not the
    /// grey plate's.
    private func topEdge(_ frame: FrameReadback, column: Int) -> Int {
        let grey = try? render(scene(#""amount":0"#)).pixels[column]
        for y in 0..<frame.height {
            let p = frame.pixels[y * frame.width + column]
            if let grey, abs(p.x - grey.x) + abs(p.y - grey.y) + abs(p.z - grey.z) > 0.02 { return y }
        }
        return frame.height
    }

    func testZeroAmountIsTheChildUnchanged() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let off = try render(scene(#""amount":0,"refraction":40,"glow":1"#), time: 1.3, audio: steady(1))
        let plain = try render(scene(#""amount":0"#, type: "Group"))
        for (a, b) in zip(off.pixels, plain.pixels) {
            XCTAssertEqual(a.x, b.x, accuracy: 1e-3)
            XCTAssertEqual(a.y, b.y, accuracy: 1e-3)
            XCTAssertEqual(a.z, b.z, accuracy: 1e-3)
        }
    }

    func testTheFormCoversItsBoxAndNotTheCorners() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let frame = try render(scene(##""glow":0,"refraction":0,"palette":["#ff0000"]"##))
        let plain = try render(scene(#""amount":0"#))
        // Inside, the gradient replaces the grey (the red palette shows); the far corner keeps the plate.
        let inside = frame.pixels[64 * 128 + 40]
        XCTAssertGreaterThan(abs(inside.x - plain.pixels[64 * 128 + 40].x), 0.01)
        XCTAssertEqual(frame.pixels[4 * 128 + 4].x, plain.pixels[4 * 128 + 4].x, accuracy: 1e-3)
    }

    func testLoudBandsGrowTheForm() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let props = ##""glow":0,"refraction":0,"bulge":0.8,"palette":["#ff0000"]"##
        let quiet = topEdge(try render(scene(props), time: 1, audio: steady(0)), column: 40)
        let loud = topEdge(try render(scene(props), time: 1, audio: steady(1)), column: 40)
        // At rest the form is 32 px tall (rows 48 to 80); bands at 1 with bulge 0.8 make it about 1.8 times as tall.
        XCTAssertGreaterThan(quiet - loud, 8, "quiet top \(quiet), loud top \(loud)")
    }

    func testMirrorKeepsTheFormSymmetric() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Only the low band is loud: without mirror the left end grows; with mirror both ends match.
        let frames = 30
        var bands = [Float](repeating: 0, count: frames * 4)
        for f in 0..<frames { bands[f * 4] = 1 }
        let lowOnly = AudioAnalysis(frameRate: 10, bandCount: 4, duration: 3, levels: [Float](repeating: 0.25, count: frames), bands: bands)
        let props = ##""glow":0,"refraction":0,"bulge":0.8,"bandCount":4,"palette":["#ff0000"]"##
        let plain = try render(scene(props), time: 1, audio: lowOnly)
        XCTAssertLessThan(topEdge(plain, column: 40) + 4, topEdge(plain, column: 87))
        let mirrored = try render(scene(props + #","mirror":true"#), time: 1, audio: lowOnly)
        XCTAssertEqual(topEdge(mirrored, column: 40), topEdge(mirrored, column: 87), accuracy: 1)
    }

    func testLoudBandsGrowTheLobes() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // The lobes shape: the centre lobe (over column 64) is taller when the bands are loud.
        let props = ##""shape":"lobes","lobes":5,"line":0,"glow":0,"refraction":0,"spin":0,"bulge":0.8,"mirror":true,"palette":["#ff0000"],"edgeColor":"#0000ff""##
        let quiet = topEdge(try render(scene(props), time: 1, audio: steady(0)), column: 64)
        let loud = topEdge(try render(scene(props), time: 1, audio: steady(1)), column: 64)
        XCTAssertLessThan(quiet, 64, "the lobe shows at rest")
        XCTAssertGreaterThan(quiet - loud, 6, "quiet top \(quiet), loud top \(loud)")
    }

    func testTheBlobsAreOneConnectedShapeThatGrowsWhenLoud() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // The blobs shape: every column along the centre row, inside the form's span, is covered (no gaps between
        // blobs), and loud bands make the form taller.
        let props = ##""shape":"blobs","lobes":5,"line":0,"glow":0,"refraction":0,"spin":0,"bulge":0.8,"mirror":true,"palette":["#ff0000"],"edgeColor":"#ff0000""##
        let quiet = try render(scene(props), time: 1, audio: steady(0))
        let plain = try render(scene(#""amount":0"#))
        for column in 36...92 {
            let p = quiet.pixels[64 * 128 + column], g = plain.pixels[64 * 128 + column]
            XCTAssertGreaterThan(abs(p.x - g.x) + abs(p.y - g.y) + abs(p.z - g.z), 0.05, "column \(column) is not covered")
        }
        let quietTop = topEdge(quiet, column: 64)
        let loudTop = topEdge(try render(scene(props), time: 1, audio: steady(1)), column: 64)
        XCTAssertGreaterThan(quietTop - loudTop, 6, "quiet top \(quietTop), loud top \(loudTop)")
    }

    func testTheSameTimeGivesTheSamePicture() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let props = ##""cycle":0.5,"palette":["#ff0000","#00ff00","#0000ff"]"##
        let a = try render(scene(props), time: 2.2, audio: steady(0.5))
        let b = try render(scene(props), time: 2.2, audio: steady(0.5))
        XCTAssertEqual(a.pixels, b.pixels)
    }

    func testBandsDoNotRecompose() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(scene(#""glow":0"#).utf8))
        renderer.setAudioAnalysis(steady(0.7))
        renderer.setTime(1.0)
        _ = try renderer.renderOffscreen(size: RenderSize(width: 128, height: 128))
        let composed = renderer.composeCount
        renderer.setTime(2.0)
        _ = try renderer.renderOffscreen(size: RenderSize(width: 128, height: 128))
        XCTAssertEqual(renderer.composeCount, composed, "the bands must not recompose the scene (I-AUD-1)")
    }

    func testBandsAreSmoothedOverTheLastFrames() throws {
        // A burst that starts at 1.0 s reaches the form gradually: right at the start it counts only for the newest frame.
        let frames = 30
        var bands = [Float](repeating: 0, count: frames * 4)
        for f in 10..<frames { for b in 0..<4 { bands[f * 4 + b] = 1 } }
        let analysis = AudioAnalysis(frameRate: 10, bandCount: 4, duration: 3, levels: [Float](repeating: 0, count: frames), bands: bands)
        let start = SceneComposer.soundFormSource(analysis, time: 1.0)
        let later = SceneComposer.soundFormSource(analysis, time: 1.5)
        XCTAssertLessThan(start[0], 0.9)
        XCTAssertGreaterThan(start[0], 0.1)
        XCTAssertEqual(later[0], 1, accuracy: 1e-5)
    }
}
