import Foundation
import Testing
@testable import LumenEngine

/// I-REN-5: scene positions are top-left origin, y down, as in the web reference and SVG.
@Suite("Coordinates (real renderer)")
struct CoordinateTests {
    @Test("I-REN-5: a Line at y = 0.2 draws in the top part of the frame")
    func lineIsYDown() throws {
        let json = ##"""
        {"schemaVersion":1,"canvas":{"width":64,"height":64},"root":{"type":"Group","children":[
          {"type":"SolidColor","props":{"color":"#000000"}},
          {"type":"Line","props":{"color":"#ffffff","pointA":{"x":0.1,"y":0.2},"pointB":{"x":0.9,"y":0.2},"thickness":0.06}}]}}
        """##
        let renderer = try ShaderRenderer()
        try renderer.setScene(SceneDocument.decode(json: Data(json.utf8)))
        let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 64, height: 64)))
        let top = frame.pixels[13 * 64 + 32]      // row 13 of 64 is y = 0.2 from the top
        let bottom = frame.pixels[51 * 64 + 32]   // row 51 is y = 0.8 from the top
        #expect(top.x > 0.5, "top row = \(top)")
        #expect(bottom.x < 0.1, "bottom row = \(bottom)")
    }
}
