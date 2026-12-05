import Foundation
import Metal
import Testing
@testable import LumenEngine

/// I-REN-7: every layer is premultiplied, so the frame a host receives is premultiplied and `OutputTransform` reads
/// premultiplied colour.
@Suite("Alpha convention (real renderer)")
struct AlphaConventionTests {
    /// A half-transparent red layer over nothing, as the renderer hands it to a host.
    private func halfRedFrame() throws -> SIMD4<Float> {
        let json = ##"{"schemaVersion":1,"canvas":{"width":8,"height":8},"root":{"type":"Group","children":[{"type":"SolidColor","props":{"color":"#ff0000","opacity":0.5}}]}}"##
        let renderer = try ShaderRenderer()
        try renderer.setScene(SceneDocument.decode(json: Data(json.utf8)))
        let texture = try renderer.renderOffscreen(size: RenderSize(width: 8, height: 8))
        return try renderer.readLinearPixels(from: texture).pixels[4 * 8 + 4]
    }

    @Test("I-REN-7: the frame a host receives is premultiplied")
    func frameIsPremultiplied() throws {
        let pixel = try halfRedFrame()
        #expect(abs(pixel.w - 0.5) < 0.01)
        // sRGB red is 0.82 in linear P3. Premultiplied at half alpha: 0.41. Straight would keep 0.82.
        #expect(abs(pixel.x - 0.41) < 0.02, "red = \(pixel.x)")
    }
}
