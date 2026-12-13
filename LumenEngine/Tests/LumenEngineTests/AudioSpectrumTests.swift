import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import LumenEngine

/// `AudioAnalysis`, `AudioFrame` and the `AudioSpectrum` component (I-AUD-1).
@Suite("Audio analysis and spectrum")
struct AudioSpectrumTests {
    private func analysis(frames: Int = 10, bands: Int = 8, row: (Int) -> [Float]) -> AudioAnalysis {
        var values: [Float] = []
        var levels: [Float] = []
        for frame in 0..<frames {
            let r = row(frame)
            values += r
            levels.append(r.reduce(0, +) / Float(r.count))
        }
        return AudioAnalysis(frameRate: 10, bandCount: bands, duration: Double(frames) / 10, levels: levels, bands: values)
    }

    // MARK: AudioAnalysis

    @Test("encoded data reads back equal")
    func roundTrip() throws {
        let a = analysis { frame in (0..<8).map { Float(($0 + frame) % 5) / 4 } }
        #expect(try AudioAnalysis(data: a.encoded()) == a)
    }

    @Test("bad magic, version and size throw")
    func badData() throws {
        let a = analysis { _ in [Float](repeating: 0.5, count: 8) }
        var magic = a.encoded()
        magic[0] = 0x58
        #expect(throws: LumenEngineError.self) { try AudioAnalysis(data: magic) }
        var version = a.encoded()
        version[4] = 2
        #expect(throws: LumenEngineError.self) { try AudioAnalysis(data: version) }
        #expect(throws: LumenEngineError.self) { try AudioAnalysis(data: a.encoded().dropLast()) }
        #expect(throws: LumenEngineError.self) { try AudioAnalysis(data: Data()) }
    }

    @Test("frames interpolate linearly, and times outside the audio are silent")
    func frameAt() {
        let a = analysis(frames: 2) { frame in [Float](repeating: frame == 0 ? 0 : 1, count: 8) }
        #expect(abs(a.frame(at: 0.05).level - 0.5) < 1e-6)
        #expect(abs(a.frame(at: 0.05).bands[3] - 0.5) < 1e-6)
        #expect(a.frame(at: -0.01) == AudioFrame.silent(bandCount: 8))
        #expect(a.frame(at: 0.2) == AudioFrame.silent(bandCount: 8))
    }

    @Test("low, mid and high are the means of the thirds")
    func thirds() {
        let frame = AudioFrame(level: 0.4, bands: [0, 0, 0.3, 0.6, 0.6, 0.6, 1, 1, 1])
        #expect(abs(frame.value(.level) - 0.4) < 1e-6)
        #expect(abs(frame.value(.low) - 0.1) < 1e-6)
        #expect(abs(frame.value(.mid) - 0.6) < 1e-6)
        #expect(abs(frame.value(.high) - 1) < 1e-6)
    }

    // MARK: Render

    private func sceneJSON(style: String = "bars", mirror: Bool = true, bands: Int = 8, width: Double = 1,
                           barWidth: Double = 0.5, extra: String = "") -> String {
        """
        {"schemaVersion":1,"canvas":{"width":64,"height":32},"root":{"type":"Group","children":[
          {"type":"SolidColor","id":"bg","props":{"color":"#000000"}},
          {"type":"AudioSpectrum","id":"spec","props":{"style":"\(style)","color":"#ffffff","center":{"x":0.5,"y":0.5},
           "width":\(width),"height":0.8,"bandCount":\(bands),"barWidth":\(barWidth),"roundness":0,"mirror":\(mirror),
           "gain":1,"floor":0.02,"glow":0}}]}\(extra)}
        """
    }

    private func render(_ renderer: ShaderRenderer, size: RenderSize = RenderSize(width: 64, height: 32)) throws -> FrameReadback {
        try renderer.readLinearPixels(from: renderer.renderOffscreen(size: size))
    }

    /// 64 × 32, 8 slots of 8 px, bars 4 px wide centered in their slots. Even slots are high, odd slots are 0.
    private let alternating: [Float] = [1, 0, 1, 0, 1, 0, 1, 0]

    @Test("high bands light the bar positions and leave the gaps dark")
    func barsAtBandPositions() throws {
        let renderer = try ShaderRenderer()
        try renderer.setScene(SceneDocument.decode(json: Data(sceneJSON().utf8)))
        renderer.setAudioAnalysis(analysis { _ in alternating })
        renderer.setTime(0.2)
        let frame = try render(renderer)
        func at(_ x: Int, _ y: Int) -> Float { frame.pixels[y * 64 + x].x }
        #expect(at(4, 16) > 0.3 && at(4, 5) > 0.3 && at(4, 27) > 0.3, "bar 0 = \(at(4, 16)) \(at(4, 5)) \(at(4, 27))")
        #expect(at(20, 8) > 0.3, "bar 2")
        #expect(at(12, 8) < 0.05 && at(12, 24) < 0.05, "slot 1 is quiet: \(at(12, 8))")
        #expect(at(0, 16) < 0.05 && at(7, 16) < 0.05, "gap beside bar 0")
        #expect(at(4, 1) < 0.05 && at(4, 30) < 0.05, "above and below the full bar height")
    }

    @Test("with all bands 0 only the floor height shows")
    func floorOnly() throws {
        let renderer = try ShaderRenderer()
        try renderer.setScene(SceneDocument.decode(json: Data(sceneJSON().utf8)))
        renderer.setAudioAnalysis(analysis { _ in [Float](repeating: 0, count: 8) })
        renderer.setTime(0.2)
        let frame = try render(renderer)
        #expect(frame.pixels[8 * 64 + 4].x < 0.05, "no bar above the floor")
        #expect(frame.pixels[16 * 64 + 4].x > 0.01, "the floor line is there: \(frame.pixels[16 * 64 + 4].x)")
    }

    @Test("a wave fills the height under a loud band")
    func waveStyle() throws {
        let renderer = try ShaderRenderer()
        try renderer.setScene(SceneDocument.decode(json: Data(sceneJSON(style: "wave").utf8)))
        renderer.setAudioAnalysis(analysis { _ in [Float](repeating: 1, count: 8) })
        renderer.setTime(0.2)
        let frame = try render(renderer)
        #expect(frame.pixels[16 * 64 + 32].x > 0.3 && frame.pixels[6 * 64 + 32].x > 0.3)
        #expect(frame.pixels[1 * 64 + 32].x < 0.05)
    }

    @Test("I-AUD-1: another audio frame changes the pixels without a recompose")
    func bandsDoNotRecompose() throws {
        let timeline = ##","timeline":{"tracks":[{"target":"bg.opacity","keys":[{"t":0,"v":1},{"t":1,"v":1}]}]}"##
        for json in [sceneJSON(), sceneJSON(extra: timeline)] {
            let renderer = try ShaderRenderer()
            try renderer.setScene(SceneDocument.decode(json: Data(json.utf8)))
            renderer.setAudioAnalysis(analysis { frame in frame < 5 ? alternating : alternating.reversed() })
            renderer.setTime(0.2)
            let first = try render(renderer)
            let composed = renderer.composeCount
            renderer.setTime(0.7)
            let second = try render(renderer)
            #expect(renderer.composeCount == composed, "the bands must not recompose the scene")
            #expect(first.pixels[8 * 64 + 4].x > 0.3 && first.pixels[8 * 64 + 12].x < 0.05)
            #expect(second.pixels[8 * 64 + 4].x < 0.05 && second.pixels[8 * 64 + 12].x > 0.3)
        }
    }

    @Test("a mirror-less bar grows up from the center line")
    func upwardOnly() throws {
        let renderer = try ShaderRenderer()
        try renderer.setScene(SceneDocument.decode(json: Data(sceneJSON(mirror: false).utf8)))
        renderer.setAudioAnalysis(analysis { _ in alternating })
        renderer.setTime(0.2)
        let frame = try render(renderer)
        #expect(frame.pixels[10 * 64 + 4].x > 0.3, "above the center")
        #expect(frame.pixels[22 * 64 + 4].x < 0.05, "below the center")
    }

    /// Writes the 960 × 270 picture when `LUMEN_SPECTRUM_PNG` names a file. A normal run writes nothing.
    @Test("speech-like bands draw a picture")
    func picture() throws {
        guard let path = ProcessInfo.processInfo.environment["LUMEN_SPECTRUM_PNG"] else { return }
        let json = """
        {"schemaVersion":1,"canvas":{"width":960,"height":270},"root":{"type":"Group","children":[
          {"type":"SolidColor","props":{"color":"#0b1020"}},
          {"type":"AudioSpectrum","props":{"style":"bars","color":"#7fd1ff","center":{"x":0.5,"y":0.5},"width":0.8,
           "height":0.7,"bandCount":48,"barWidth":0.55,"roundness":1,"mirror":true,"gain":1,"floor":0.02,"glow":0.35}}]}}
        """
        let bands: [Float] = (0..<48).map { i in
            let envelope = exp(-pow((Double(i) - 10) / 14, 2))
            return Float(envelope * (0.55 + 0.45 * pow(sin(Double(i) * 1.7), 2)))
        }
        let renderer = try ShaderRenderer()
        try renderer.setScene(SceneDocument.decode(json: Data(json.utf8)))
        renderer.setAudioAnalysis(analysis(bands: 48) { _ in bands })
        renderer.setTime(0.2)
        let frame = try render(renderer, size: RenderSize(width: 960, height: 270))
        var bytes = [UInt8](repeating: 0, count: frame.pixels.count * 4)
        func encode(_ v: Float) -> UInt8 {
            let c = min(max(v, 0), 1)
            return UInt8((c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055) * 255 + 0.5)
        }
        for (i, p) in frame.pixels.enumerated() {
            bytes[i * 4] = encode(p.x); bytes[i * 4 + 1] = encode(p.y); bytes[i * 4 + 2] = encode(p.z); bytes[i * 4 + 3] = 255
        }
        let context = try #require(CGContext(
            data: &bytes, width: 960, height: 270, bitsPerComponent: 8, bytesPerRow: 960 * 4,
            space: CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    @Test("tip colours show only on tall bars, colour 2 at the tip")
    func tipsOnlyOnTallBars() throws {
        let renderer = try ShaderRenderer()
        let tips = ##","tips":{"colors":["#ff0000","#0000ff"],"threshold":0.45,"length":0.5}"##
        let json = sceneJSON().replacingOccurrences(of: #""glow":0}"#, with: #""glow":0"# + tips + "}")
        try renderer.setScene(SceneDocument.decode(json: Data(json.utf8)))
        renderer.setAudioAnalysis(analysis { _ in [1, 0.3, 1, 0.3, 1, 0.3, 1, 0.3] })
        renderer.setTime(0.2)
        let frame = try render(renderer)
        func at(_ x: Int, _ y: Int) -> SIMD4<Float> { frame.pixels[y * 64 + x] }
        // Bar 0 is full height (rows 3...28): near its tip it is between red and blue, more blue; its middle stays white.
        #expect(at(4, 4).z > at(4, 4).x && at(4, 4).x > 0.1 && at(4, 4).y < 0.1, "tall tip \(at(4, 4))")
        #expect(at(4, 16).x > 0.8 && at(4, 16).z > 0.8, "tall middle \(at(4, 16))")
        // Bar 1 is short (0.3 of the height): its tip stays white.
        #expect(at(12, 13).x > 0.8 && at(12, 13).y > 0.8, "short tip \(at(12, 13))")
    }

    @Test("tips only draws just the coloured tips of tall bars")
    func tipsOnly() throws {
        let renderer = try ShaderRenderer()
        let tips = ##","tips":{"colors":["#ff0000","#0000ff"],"threshold":0.45,"length":0.5,"only":true}"##
        let json = sceneJSON().replacingOccurrences(of: #""glow":0}"#, with: #""glow":0"# + tips + "}")
        try renderer.setScene(SceneDocument.decode(json: Data(json.utf8)))
        renderer.setAudioAnalysis(analysis { _ in [1, 0.3, 1, 0.3, 1, 0.3, 1, 0.3] })
        renderer.setTime(0.2)
        let frame = try render(renderer)
        func at(_ x: Int, _ y: Int) -> SIMD4<Float> { frame.pixels[y * 64 + x] }
        // Over the black background: the tall tip is coloured, the rest of the bars leave the background showing.
        #expect(at(4, 4).x + at(4, 4).z > 0.3 && at(4, 4).y < 0.1, "tall tip \(at(4, 4))")
        #expect(at(4, 16).x + at(4, 16).y + at(4, 16).z < 0.05, "tall middle is clear \(at(4, 16))")
        #expect(at(12, 13).x + at(12, 13).y + at(12, 13).z < 0.05, "short bar is clear \(at(12, 13))")
    }
}
