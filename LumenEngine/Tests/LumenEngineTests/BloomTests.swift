import Metal
import XCTest
@testable import LumenEngine

/// Native Bloom: the mip-chain glow and mist (no web original).
final class BloomTests: XCTestCase {
    /// Black canvas with a white horizontal line through the middle, under a Bloom.
    private func scene(_ bloom: String, size: Int = 128) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},
         "root":{"type":"Bloom","id":"bloom","props":{\(bloom)},"children":[
          {"type":"Group","id":"plate","children":[
            {"type":"SolidColor","id":"black","props":{"color":"#000000"}},
            {"type":"Line","id":"line","props":{"color":"#ffffff","thickness":0.02,
              "pointA":{"x":0.1,"y":0.5},"pointB":{"x":0.9,"y":0.5}}}]}]}}
        """
    }

    private func render(_ json: String, size: Int) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    /// Mean of the red channel in a square of `radius` texels around a uv point.
    private func mean(_ frame: FrameReadback, u: Float, v: Float, radius: Int = 2) -> Float {
        let cx = Int(u * Float(frame.width)), cy = Int(v * Float(frame.height))
        var sum: Float = 0
        var count: Float = 0
        for y in (cy - radius)...(cy + radius) {
            for x in (cx - radius)...(cx + radius) {
                sum += frame.pixels[y * frame.width + x].x
                count += 1
            }
        }
        return sum / count
    }

    private let glowOnly = #""intensity":1,"threshold":0.5,"mist":0,"veil":0,"dispersion":0,"shoulder":0"#

    func testGlowSpreadsIntoTheDark() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let frame = try render(scene(glowOnly), size: 128)
        let near = mean(frame, u: 0.5, v: 0.56)
        let far = mean(frame, u: 0.5, v: 0.8)
        XCTAssertGreaterThan(near, 0.002, "The glow lights the dark next to the line.")
        XCTAssertGreaterThan(near, far, "The glow falls off with distance.")
    }

    func testAllOffPassesTheChildThrough() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let off = #""intensity":0,"mist":0,"veil":0,"shoulder":0"#
        let frame = try render(scene(off), size: 128)
        XCTAssertEqual(mean(frame, u: 0.5, v: 0.56), 0, accuracy: 1e-3)
        XCTAssertGreaterThan(mean(frame, u: 0.5, v: 0.5, radius: 0), 0.9)
    }

    func testSpreadDoesNotDependOnRenderSize() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let json = scene(glowOnly, size: 128)
        let small = try render(json, size: 128)
        let large = try render(json, size: 256)
        for v: Float in [0.56, 0.62, 0.7] {
            let a = mean(small, u: 0.5, v: v)
            let b = mean(large, u: 0.5, v: v, radius: 4)
            XCTAssertEqual(a, b, accuracy: max(0.15 * a, 2e-3), "glow at v = \(v)")
        }
    }

    func testMistAddsASecondChainOnlyWhenUsed() throws {
        func chains(_ props: String) throws -> Int {
            let document = try SceneDocument.decode(json: Data(scene(props).utf8))
            let ir = try SceneComposer.compose(document)
            return ir.steps.filter { if case .bloomChain = $0 { return true } else { return false } }.count
        }
        XCTAssertEqual(try chains(glowOnly), 1)
        XCTAssertEqual(try chains(#""mist":0.3"#), 2)
    }
}
