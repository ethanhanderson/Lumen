import Metal
import XCTest
@testable import LumenEngine

/// The analogue video passes ported from VHS Productions: AnalogSignal, VHSTape, CRT and Dither.
final class AnalogVideoTests: XCTestCase {
    private let size = 256

    private func render(_ json: String, time: Double = 0, renderer: ShaderRenderer? = nil, side: Int? = nil) throws -> FrameReadback {
        // A given renderer already holds the scene, so its step cache carries over between frames.
        let renderer = try renderer ?? {
            let fresh = try ShaderRenderer()
            try fresh.setScene(json: Data(json.utf8))
            return fresh
        }()
        renderer.setTime(time)
        let side = side ?? size
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: side, height: side)))
    }

    /// A white upright bar (x 0.45..0.55, the full height) on black, wrapped in `wrapper` when given.
    private func barScene(_ wrapper: String?) -> String {
        let bar = """
        {"type":"Line","id":"bar","props":{"color":"#ffffff","thickness":0.1,"capStart":"square","capEnd":"square",
          "pointA":{"x":0.5,"y":-0.05},"pointB":{"x":0.5,"y":1.05}}}
        """
        let back = ##"{"type":"SolidColor","id":"k","props":{"color":"#000000"}}"##
        let content = wrapper.map { #"{"type":"\#($0),"children":[\#(back),\#(bar)]}"# } ?? #"{"type":"Group","id":"ink","children":[\#(back),\#(bar)]}"#
        return """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},"root":{"type":"Group","id":"g","children":[\(content)]}}
        """
    }

    /// A flat colour wrapped in `wrapper`.
    private func flatScene(_ wrapper: String, color: String = "#ffffff") -> String {
        """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},"root":{"type":"Group","id":"g","children":[
          {"type":"\(wrapper),"children":[{"type":"SolidColor","id":"c","props":{"color":"\(color)"}}]}]}}
        """
    }

    private func maxDifference(_ a: FrameReadback, _ b: FrameReadback) -> Float {
        zip(a.pixels, b.pixels).map { max(abs($0.x - $1.x), max(abs($0.y - $1.y), abs($0.z - $1.z))) }.max() ?? 0
    }

    /// Centre column of the bar's green in one row (the mean x of pixels brighter than 0.3), nil if none. Green, because
    /// the colour lag moves red and blue.
    private func barCentre(_ f: FrameReadback, row: Int) -> Double? {
        let xs = (0..<size).filter { f.pixels[row * size + $0].y > 0.3 }
        return xs.isEmpty ? nil : Double(xs.reduce(0, +)) / Double(xs.count)
    }

    func testAnalogSignalChangesWithTimeAndDependsOnlyOnTime() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let scene = barScene(#"AnalogSignal","id":"s","props":{"jitter":6,"tear":0.6,"snow":0.3}"#)
        let shared = try ShaderRenderer()
        try shared.setScene(json: Data(scene.utf8))
        let first = try render(scene, time: 0, renderer: shared)
        let later = try render(scene, time: 0.5, renderer: shared)
        XCTAssertGreaterThan(maxDifference(first, later), 0.1, "the faults change from frame to frame")
        // I-REN-4: the cached renderer at 0.5 s equals a fresh one at 0.5 s.
        let fresh = try render(scene, time: 0.5)
        XCTAssertEqual(maxDifference(later, fresh), 0, accuracy: 1e-5)
    }

    func testAnalogSignalCleanDefaultsKeepTheBarInPlace() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let clean = try render(barScene(nil))
        let signal = try render(barScene(#"AnalogSignal","id":"s""#))
        for row in [64, 128, 192] {
            let a = try XCTUnwrap(barCentre(clean, row: row)), b = try XCTUnwrap(barCentre(signal, row: row))
            XCTAssertEqual(a, b, accuracy: 3, "row \(row): a clean signal moves the bar by under 3 px")
        }
    }

    func testVHSTapeLeansTheTopAndShearsTheBottom() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // I-REN-5: uv is y-down, so the flag lean is in the top rows and the head-switch shear in the bottom rows.
        let clean = try render(barScene(nil))
        var shift = (top: 0.0, middle: 0.0, bottom: 0.0)
        let times = [0.0, 0.2, 0.4, 0.6]
        for time in times {
            let tape = try render(barScene(#"VHSTape","id":"t","props":{"wear":1,"tracking":0}"#), time: time)
            func moved(_ row: Int) throws -> Double { abs(try XCTUnwrap(barCentre(tape, row: row)) - XCTUnwrap(barCentre(clean, row: row))) }
            shift.top += try moved(1) / Double(times.count)
            shift.middle += try moved(128) / Double(times.count)
            shift.bottom += try moved(254) / Double(times.count)
        }
        XCTAssertGreaterThan(shift.top, shift.middle + 1, "mean shift: top \(shift.top) px, middle \(shift.middle) px")
        XCTAssertGreaterThan(shift.bottom, shift.middle + 4, "mean shift: bottom \(shift.bottom) px, middle \(shift.middle) px")
    }

    func testCRTCutsScanLines() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let tube = try render(flatScene(#"CRT","id":"t","props":{"tube":"none","lines":32,"scanDepth":1,"beamDark":0.2,"beamBright":0.2,"cornerDim":0,"halo":0}"#, color: "#808080"))
        let column = (0..<size).map { tube.pixels[$0 * size + size / 2].y }
        let low = column[64..<192].min() ?? 0, high = column[64..<192].max() ?? 0
        XCTAssertGreaterThan(high, low * 2, "lines bright \(high), gaps \(low)")
    }

    func testCRTMonoTubeHasThePhosphorHue() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let tube = try render(flatScene(##"CRT","id":"t","props":{"tube":"mono","phosphor":"#70ff95"}"##))
        let p = tube.pixels[(size / 2) * size + size / 2]
        XCTAssertGreaterThan(p.y, p.x * 2, "green leads red: \(p)")
        XCTAssertGreaterThan(p.y, p.z, "green leads blue: \(p)")
    }

    func testMonoDitherHasOnlyTwoLevels() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let dither = try render(flatScene(#"Dither","id":"d","props":{"mono":true,"levels":2,"size":4}"#, color: "#808080"))
        let values = Set(dither.pixels.map { ($0.y * 100).rounded() })
        XCTAssertLessThanOrEqual(values.count, 2, "levels: \(values.sorted())")
        let lit = dither.pixels.filter { $0.y > 0.5 }.count
        XCTAssertGreaterThan(lit, size * size / 5, "mid grey lights part of the dots")
        XCTAssertLessThan(lit, size * size * 4 / 5)
    }

    func testEveryAnalogComponentIsDeterministic() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let wrappers = [
            #"AnalogSignal","id":"s","props":{"glitch":0.6,"degauss":0.5,"static":0.3,"roll":0.6}"#,
            #"VHSTape","id":"t","props":{"tracking":0.85}"#,
            #"CRT","id":"t","props":{"tube":"grille","shutter":1}"#,
            #"Dither","id":"d""#,
        ]
        for wrapper in wrappers {
            let a = try render(barScene(wrapper), time: 1.3), b = try render(barScene(wrapper), time: 1.3)
            XCTAssertEqual(maxDifference(a, b), 0, accuracy: 1e-6, wrapper)
        }
    }

    /// `fps` 0 holds a pass on frame 0: a still keeps one frame of the noise, and `seed` picks which.
    func testFpsZeroHoldsOneFrameThatTheSeedPicks() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let wrappers = [
            #"AnalogSignal","id":"s","props":{"fps":0,"jitter":6,"tear":0.6,"snow":0.3,"roll":0.6,"glitch":0.6"#,
            #"VHSTape","id":"t","props":{"fps":0,"tracking":0.85"#,
            #"CRT","id":"t","props":{"fps":0,"shutter":1"#,
        ]
        for wrapper in wrappers {
            let first = try render(barScene(wrapper + "}"), time: 0), later = try render(barScene(wrapper + "}"), time: 1.7)
            XCTAssertEqual(maxDifference(first, later), 0, accuracy: 1e-6, "\(wrapper): the picture holds")
        }
        for wrapper in wrappers.prefix(2) {
            let one = try render(barScene(wrapper + #","seed":1}"#)), two = try render(barScene(wrapper + #","seed":2}"#))
            XCTAssertGreaterThan(maxDifference(one, two), 0.05, "\(wrapper): the seed picks another frame of noise")
        }
    }

    func testDegaussThumpsOnTheFirstFrame() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let off = try render(barScene(#"AnalogSignal","id":"s","props":{"snow":0}"#))
        let thump = try render(barScene(#"AnalogSignal","id":"s","props":{"snow":0,"degauss":1}"#))
        XCTAssertGreaterThan(maxDifference(off, thump), 0.2, "frame 0 is the start of a thump")
    }

    func testEveryFrameOfAHoldOneTapeIsNew() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Exact frame times k / fps round in float32 (at 29.97 fps, frames 1, 2, 4, 7 and 8 land under k); each must still
        // reach its own frame, not repeat the one before it.
        let scene = barScene(#"VHSTape","id":"t","props":{"hold":1,"tracking":0.6,"fps":29.97}"#)
        let shared = try ShaderRenderer()
        try shared.setScene(json: Data(scene.utf8))
        var previous = try render(scene, time: 0, renderer: shared)
        for k in 1...12 {
            let frame = try render(scene, time: Double(k) / 29.97, renderer: shared)
            XCTAssertGreaterThan(maxDifference(previous, frame), 0.01, "frame \(k) repeats frame \(k - 1)")
            previous = frame
        }
    }

    /// I-REN-4: a 2x render, averaged down, shows the picture of a 1x render (noise is in canvas pixels).
    func testSignalAndTapeDoNotDependOnRenderSize() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        for wrapper in [#"AnalogSignal","id":"s","props":{"jitter":3,"snow":0.2,"colorLag":4}"#, #"VHSTape","id":"t""#] {
            let small = try render(barScene(wrapper), time: 0.4)
            let large = try render(barScene(wrapper), time: 0.4, side: size * 2)
            var total: Float = 0
            for y in 0..<size {
                for x in 0..<size {
                    let i = 2 * y * 2 * size + 2 * x
                    let avg = (large.pixels[i] + large.pixels[i + 1] + large.pixels[i + 2 * size] + large.pixels[i + 2 * size + 1]) / 4
                    let d = avg - small.pixels[y * size + x]
                    total += max(abs(d.x), max(abs(d.y), abs(d.z)))
                }
            }
            let mean = total / Float(size * size)
            XCTAssertLessThan(mean, 0.03, "\(wrapper): mean difference \(mean)")
        }
    }
}
