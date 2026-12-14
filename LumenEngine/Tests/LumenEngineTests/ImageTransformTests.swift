import Foundation
import Testing
@testable import LumenEngine

/// ImageTexture `transform` scale and rotation reach the photo draw, also when a timeline track moves them.
@Suite("ImageTexture transform")
struct ImageTransformTests {
    private func document(_ transform: String, timeline: String = "") throws -> SceneDocument {
        let json = """
        {"schemaVersion":1,"canvas":{"width":64,"height":32},\(timeline)"root":{"type":"Group","children":[
          {"type":"ImageTexture","id":"photo","props":{"url":"p.jpg","objectFit":"cover","transform":{\(transform)}}}]}}
        """
        return try SceneDocument.decode(json: Data(json.utf8))
    }

    private func photoUniforms(_ document: SceneDocument) throws -> NodeUniforms? {
        for step in try SceneComposer.compose(document).steps {
            if case .draw(let call) = step, call.entry == "fragment_Image" { return call.uniforms }
        }
        return nil
    }

    @Test func scaleAndRotationReachThePhotoDraw() throws {
        let u = try #require(try photoUniforms(document(#""scale":1.2,"rotation":10,"anchorX":0.4,"offsetY":0.05"#)))
        #expect(u.p2 == SIMD4<Float>(1.2, 10, 0.4, 0.5))
        #expect(u.p1.y == 0.05)
        let plain = try #require(try photoUniforms(document(#""scale":1,"offsetY":0.05"#)))
        #expect(plain.p2 == .zero)
    }

    @Test func aScaleTrackMovesThePhoto() throws {
        let timeline = #""timeline":{"tracks":[{"target":"photo.transform.scale","wave":{"shape":"sin","base":1.06,"amplitude":0.03,"rate":0.008}}]},"#
        let doc = try document(#""scale":1,"edges":"mirror""#, timeline: timeline)
        let start = try #require(try photoUniforms(TimelineEvaluator.evaluate(doc, at: 0)))
        let later = try #require(try photoUniforms(TimelineEvaluator.evaluate(doc, at: 196)))
        #expect(abs(start.p2.x - 1.06) < 1e-5)
        #expect(later.p2.x > 1.085)
    }
}
