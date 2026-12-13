import Metal
import XCTest
@testable import LumenEngine

/// Native Ripple: concentric rings that bend the child along the radius, optionally carrying audio outward.
final class RippleTests: XCTestCase {
    /// Black canvas with a white vertical line at x = 0.75, wrapped in a Ripple centred at (0.25, 0.5).
    private func scene(_ props: String, size: Int = 128) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},
         "root":{"type":"Ripple","id":"fx","props":{"center":{"x":0.25,"y":0.5},\(props)},"children":[
          {"type":"Group","id":"plate","children":[
            {"type":"SolidColor","id":"black","props":{"color":"#000000"}},
            {"type":"Line","id":"line","props":{"color":"#ffffff","thickness":0.03,"capStart":"square","capEnd":"square",
              "pointA":{"x":0.75,"y":-0.5},"pointB":{"x":0.75,"y":1.5}}}]}]}}
        """
    }

    private func render(_ json: String, size: Int, time: Double = 0, audio: AudioAnalysis? = nil) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        renderer.setAudioAnalysis(audio)
        renderer.setTime(time)
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    /// Centroid of the line along the middle row, in canvas px (128-px canvas).
    private func lineX(_ frame: FrameReadback) -> Float {
        let y = frame.height / 2
        var sum: Float = 0, weight: Float = 0
        for x in 0..<frame.width {
            let v = frame.pixels[y * frame.width + x].x
            sum += v * (Float(x) + 0.5)
            weight += v
        }
        return sum / max(weight, 1e-6) * 128 / Float(frame.width)
    }

    /// Where the line shows: an output pixel at x reads the child at x - shift(x), so the line sits where x - shift(x) = 96.
    private func expectedX(_ shift: (Float) -> Float) -> Float {
        var x: Float = 96
        for _ in 0..<40 { x = 96 + shift(x) }
        return x
    }

    func testZeroAmplitudeIsTheChildUnchanged() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let still = try render(scene(#""amplitude":0,"speed":1,"crest":1,"chroma":1"#), size: 128, time: 0.3)
        let plain = try render(scene(#""amplitude":0,"speed":0"#).replacingOccurrences(of: #""type":"Ripple""#, with: #""type":"Group""#), size: 128)
        for (a, b) in zip(still.pixels, plain.pixels) {
            XCTAssertEqual(a.x, b.x, accuracy: 1e-3)
            XCTAssertEqual(a.z, b.z, accuracy: 1e-3)
        }
    }

    func testRingsTravelOutward() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // The line is 64 px from the centre; wavelength 51.2 puts it at 1.25 rings, where cos = 0 at time 0. An eighth of a
        // cycle later an outward ring has cos = +0.71 there (the line moves outward, +x); an inward ring has -0.71.
        let base = #""wavelength":51.2,"amplitude":6,"decay":0"#
        let rest = lineX(try render(scene(base + #","speed":1"#), size: 128, time: 0))
        let outward = lineX(try render(scene(base + #","speed":1"#), size: 128, time: 0.125))
        let inward = lineX(try render(scene(base + #","speed":-1"#), size: 128, time: 0.125))
        func ring(_ speed: Float) -> (Float) -> Float { { x in 6 * cos(2 * .pi * ((x - 32) / 51.2 - speed * 0.125)) } }
        XCTAssertEqual(rest, 96, accuracy: 0.5)
        XCTAssertGreaterThan(outward - rest, 2)
        XCTAssertEqual(outward, expectedX(ring(1)), accuracy: 0.5)
        XCTAssertEqual(inward, expectedX(ring(-1)), accuracy: 0.5)
    }

    func testBendIsInCanvasPixelsAtEveryRenderSize() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // At wavelength 64 the line sits on a full ring (cos = 1): it moves outward by the amplitude, at 1x and at 2x.
        let props = #""wavelength":64,"amplitude":5,"decay":0,"speed":0"#
        let small = lineX(try render(scene(props), size: 128))
        let large = lineX(try render(scene(props), size: 256))
        XCTAssertEqual(small, 101, accuracy: 0.8)
        XCTAssertEqual(large, small, accuracy: 0.5)
    }

    func testDecayFadesFarRings() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let near = lineX(try render(scene(#""wavelength":64,"amplitude":5,"decay":0,"speed":0"#), size: 128)) - 96
        let far = lineX(try render(scene(#""wavelength":64,"amplitude":5,"decay":1,"speed":0"#), size: 128)) - 96
        // One wavelength out, decay 1 leaves exp(-1) of the bend.
        XCTAssertEqual(far / near, exp(-1), accuracy: 0.1)
    }

    /// Low band 1 from 0.5 s to 1.5 s, silent elsewhere (10 frames per second, 3 s).
    private func burst() -> AudioAnalysis {
        var levels: [Float] = [], bands: [Float] = []
        for frame in 0..<30 {
            let on: Float = (5...15).contains(frame) ? 1 : 0
            levels.append(on)
            bands += [on, on, on]
        }
        return AudioAnalysis(frameRate: 10, bandCount: 3, duration: 3, levels: levels, bands: bands)
    }

    func testAudioHistoryHoldsPastLevels() throws {
        let json = scene(#""amplitude":0,"audio":{"band":"low","gain":10,"trail":4.2}"#)
        let ir = try SceneComposer.compose(SceneDocument.decode(json: Data(json.utf8)))
        let withAudio = SceneComposer.withAudio(ir, analysis: burst(), time: 2.0)
        let call = withAudio.steps.compactMap { step -> DrawCall? in
            if case .draw(let c) = step, c.component == "Ripple" { return c }
            return nil
        }.first
        let e = try XCTUnwrap(call?.extended)
        XCTAssertEqual(e.count, SceneComposer.rippleVectors)
        func sample(_ k: Int) -> Float { e[1 + k / 4][k % 4] }
        // Sample k is the level at 2.0 - k * 4.2 / 63 = 2.0 - k / 15 s: k 0 is now (silent), k 15 is 1.0 s (the burst),
        // k 26 is 0.27 s (before it).
        XCTAssertEqual(sample(0), 0, accuracy: 1e-4)
        XCTAssertEqual(sample(15), 1, accuracy: 1e-4)
        XCTAssertEqual(sample(26), 0, accuracy: 1e-4)
    }

    func testAudioRingCarriesTheBurstOutward() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Rings travel 64 px/s (wavelength 64, speed 1); the line is 64 px out on a full ring at whole seconds. The burst
        // (0.5 s to 1.5 s) is at the line at 2.0 s; at 1.0 s it has not reached it yet.
        let props = #""wavelength":64,"amplitude":0,"decay":0,"speed":1,"audio":{"band":"low","gain":5,"trail":4}"#
        let arrived = lineX(try render(scene(props), size: 128, time: 2.0, audio: burst()))
        let early = lineX(try render(scene(props), size: 128, time: 1.0, audio: burst()))
        XCTAssertEqual(arrived, expectedX { x in 5 * cos(2 * .pi * ((x - 32) / 64 - 2)) }, accuracy: 0.5)
        XCTAssertGreaterThan(arrived - 96, 3)
        XCTAssertEqual(early, 96, accuracy: 0.3)
    }

    func testAudioDoesNotRecompose() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let props = #""wavelength":64,"amplitude":0,"decay":0,"speed":1,"audio":{"band":"low","gain":5,"trail":4}"#
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(scene(props).utf8))
        renderer.setAudioAnalysis(burst())
        renderer.setTime(1.0)
        let early = lineX(try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 128, height: 128))))
        let composed = renderer.composeCount
        renderer.setTime(2.0)
        let arrived = lineX(try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 128, height: 128))))
        XCTAssertEqual(renderer.composeCount, composed, "the level history must not recompose the scene (I-AUD-1)")
        XCTAssertGreaterThan(arrived - early, 3)
    }

    func testSoundFadesPastTheReach() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Reach = trail x speed x wavelength = 0.5 x 1 x 64 = 32 px; the line is 64 px out. At 1.0 s the burst is loud now and
        // half a second ago, but the line is past the reach, so it does not move.
        let props = #""wavelength":64,"amplitude":0,"decay":0,"speed":1,"audio":{"band":"low","gain":5,"trail":0.5}"#
        XCTAssertEqual(lineX(try render(scene(props), size: 128, time: 1.0, audio: burst())), 96, accuracy: 0.3)
    }

    /// The level `rippleLevel` (Shaders.metal) reads `delay` seconds back from a history block.
    private func level(_ e: [SIMD4<Float>], delay: Double) -> Float {
        let k = min(max(Float(delay) / e[0].z * 63, 0), 63)
        let i = min(Int(k), 62)
        return e[1 + i / 4][i % 4] + (e[1 + (i + 1) / 4][(i + 1) % 4] - e[1 + i / 4][i % 4]) * (k - Float(i))
    }

    func testAShortBeatStaysInTheHistoryFromFrameToFrame() throws {
        // One loud analysis frame at 0.5 s (30 frames per second), narrower than a history sample (4.2 / 63 s). A ring sent at
        // 0.5 s must carry about the same level in consecutive video frames, though the sample grid moves with the time.
        var levels = [Float](repeating: 0, count: 30)
        levels[15] = 1
        let beat = AudioAnalysis(frameRate: 30, bandCount: 1, duration: 1, levels: levels, bands: levels)
        let json = scene(#""amplitude":0,"audio":{"band":"level","gain":10,"trail":4.2}"#)
        let ir = try SceneComposer.compose(SceneDocument.decode(json: Data(json.utf8)))
        func history(at time: Double) throws -> [SIMD4<Float>] {
            let ripple = SceneComposer.withAudio(ir, analysis: beat, time: time).steps.compactMap { step -> DrawCall? in
                if case .draw(let c) = step, c.component == "Ripple" { return c }
                return nil
            }.first
            return try XCTUnwrap(ripple?.extended)
        }
        for frame in 0..<4 {
            let time = 1.0 + Double(frame) / 30
            XCTAssertGreaterThan(level(try history(at: time), delay: time - 0.5), 0.9, "frame \(frame)")
        }
    }

    /// Band 0 at 1 from 0.5 s to 1.5 s; bands 1 and 2 silent (10 frames per second, 3 s).
    private func lowBurst() -> AudioAnalysis {
        var levels: [Float] = [], bands: [Float] = []
        for frame in 0..<30 {
            let on: Float = (5...15).contains(frame) ? 1 : 0
            levels.append(on)
            bands += [on, 0, 0]
        }
        return AudioAnalysis(frameRate: 10, bandCount: 3, duration: 3, levels: levels, bands: bands)
    }

    func testBarsSourceKeepsAHistoryForEachBand() throws {
        let json = scene(#""amplitude":0,"source":{"shape":"bars","width":0.5,"bands":3},"audio":{"gain":10,"trail":2.3}"#)
        let ir = try SceneComposer.compose(SceneDocument.decode(json: Data(json.utf8)))
        let call = SceneComposer.withAudio(ir, analysis: lowBurst(), time: 2.0).steps.compactMap { step -> DrawCall? in
            if case .draw(let c) = step, c.component == "Ripple" { return c }
            return nil
        }.first
        let e = try XCTUnwrap(call?.extended)
        XCTAssertEqual(e.count, SceneComposer.rippleVectors)
        XCTAssertEqual(e[SceneComposer.rippleSource], SIMD4(1, 3, 0.5, 0))
        func sample(_ band: Int, _ k: Int) -> Float {
            let i = band * SceneComposer.rippleBarHistory + k
            return e[1 + i / 4][i % 4]
        }
        // Sample k is around 2.0 - k * 2.3 / 23 = 2.0 - k / 10 s: k 0 is now (silent), k 10 is 1.0 s (the burst on band 0).
        // Bars equal bands in number, so each sample is its own band.
        XCTAssertEqual(sample(0, 0), 0, accuracy: 1e-4)
        XCTAssertEqual(sample(0, 10), 1, accuracy: 1e-4)
        XCTAssertEqual(sample(1, 10), 0, accuracy: 1e-4)
        XCTAssertEqual(sample(2, 10), 0, accuracy: 1e-4)
    }

    func testSpectrumBarsBridgeASilentSourceBand() {
        // 48 analysis bands to 40 bars: bar 37 sits on source band 44. With band 44 silent and the rest loud, the bar
        // still reads its neighbour band 45, so it moves.
        var source = [Float](repeating: 1, count: 48)
        source[44] = 0
        let bars = SceneComposer.spectrumBars(source, count: 40)
        XCTAssertEqual(bars.count, 40)
        XCTAssertGreaterThan(bars.min() ?? 0, 0.3)
        XCTAssertEqual(SceneComposer.spectrumBars([0.2, 0.4, 0.6], count: 3), [0.2, 0.4, 0.6])
    }

    func testBarsSourceWavesLeaveOnlyTheLoudBars() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A bars source along the middle row, 3 bands over the whole width: only band 0 (the left third) is loud. A
        // horizontal line 32 px below it moves on the left (a full wave there at 2.0 s) and stays put on the right.
        let json = """
        {"schemaVersion":1,"canvas":{"width":128,"height":128},
         "root":{"type":"Ripple","id":"fx","props":{"center":{"x":0.5,"y":0.5},"wavelength":32,"amplitude":0,"decay":0,"speed":1,
           "source":{"shape":"bars","width":1,"bands":3},"audio":{"gain":4,"trail":4}},"children":[
          {"type":"Group","id":"plate","children":[
            {"type":"SolidColor","id":"black","props":{"color":"#000000"}},
            {"type":"Line","id":"line","props":{"color":"#ffffff","thickness":0.03,"capStart":"square","capEnd":"square",
              "pointA":{"x":-0.5,"y":0.75},"pointB":{"x":1.5,"y":0.75}}}]}]}}
        """
        let frame = try render(json, size: 128, time: 2.0, audio: lowBurst())
        func lineY(column: Int) -> Float {
            var sum: Float = 0, weight: Float = 0
            for y in 0..<frame.height {
                let v = frame.pixels[y * frame.width + column].x
                sum += v * (Float(y) + 0.5)
                weight += v
            }
            return sum / max(weight, 1e-6)
        }
        XCTAssertGreaterThan(abs(lineY(column: 20) - 96), 2)
        XCTAssertEqual(lineY(column: 108), 96, accuracy: 0.3)
    }

    func testFieldPatternDisplacesWithoutRings() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let plain = try render(scene(#""pattern":"field","amplitude":0,"speed":0"#), size: 128)
        let bent = try render(scene(#""pattern":"field","wavelength":32,"amplitude":8,"decay":0,"speed":0"#), size: 128)
        let moved = try render(scene(#""pattern":"field","wavelength":32,"amplitude":8,"decay":0,"speed":1"#), size: 128, time: 0.5)
        var changed = 0, drifted = 0
        for i in plain.pixels.indices {
            if abs(plain.pixels[i].x - bent.pixels[i].x) > 0.1 { changed += 1 }
            if abs(bent.pixels[i].x - moved.pixels[i].x) > 0.1 { drifted += 1 }
        }
        XCTAssertGreaterThan(changed, 50, "the field bends the line")
        XCTAssertGreaterThan(drifted, 50, "the field drifts with speed")
    }

    func testGravityDrawsThePictureTowardTheSource() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Source at x 32, line at x 96 (64 px out). Gravity 10 px with reach 64 pulls the line toward the source by
        // about 10 * exp(-1) px; a far reach pulls it more.
        let still = lineX(try render(scene(#""amplitude":0"#), size: 128))
        let pulled = lineX(try render(scene(#""amplitude":0,"gravity":10,"gravityReach":64"#), size: 128))
        let further = lineX(try render(scene(#""amplitude":0,"gravity":10,"gravityReach":400"#), size: 128))
        XCTAssertEqual(still, 96, accuracy: 0.3)
        XCTAssertLessThan(pulled, still - 2)
        XCTAssertLessThan(further, pulled - 1)
    }

    func testGravityHoldsFullStrengthNearTheSource() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Line 64 px from the source. A short reach alone leaves it in place; a hold of 80 px keeps the full 6 px pull.
        let short = lineX(try render(scene(#""amplitude":0,"gravity":6,"gravityReach":8"#), size: 128))
        let held = lineX(try render(scene(#""amplitude":0,"gravity":6,"gravityReach":8,"gravityHold":80"#), size: 128))
        XCTAssertEqual(short, 96, accuracy: 0.5)
        XCTAssertEqual(held, 90, accuracy: 1)
    }

    func testGlowTintsTheGravityAreaOnlyWhenLoud() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let glow = ##","glow":{"colors":["#ff0000","#ff0000"],"amount":1,"threshold":0.45,"gain":1}"##
        let base = #""amplitude":0,"gravity":1,"gravityReach":64,"gravityHold":64,"audio":{"gain":0,"trail":2}"#
        func red(_ level: Float) throws -> Float {
            var levels: [Float] = [], bands: [Float] = []
            for _ in 0..<30 { levels.append(level); bands += [level, level, level] }
            let audio = AudioAnalysis(frameRate: 10, bandCount: 3, duration: 3, levels: levels, bands: bands)
            let frame = try render(scene(base + glow), size: 128, time: 2, audio: audio)
            return frame.pixels[64 * 128 + 64].x
        }
        // The plate is black near the source: the glow adds red only when the level passes the threshold.
        XCTAssertLessThan(try red(0.2), 0.02)
        XCTAssertGreaterThan(try red(1), 0.2)
    }
}
