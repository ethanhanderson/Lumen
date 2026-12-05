import Foundation
import XCTest
@testable import LumenEngine

/// Composition rules that decide what the glass samples: the scene tone map, layer `transform`, and
/// the LUT sampler of FilmStock. The pixel parity against the web library is measured with
/// `Tools/ReferenceRender` (see `CLAUDE.md`, "Web reference renderer").
final class GlassInteractionTests: XCTestCase {
    private func compose(_ json: String) throws -> CompositionIR {
        let document = try JSONDecoder().decode(SceneDocument.self, from: Data(json.utf8))
        return try SceneComposer.compose(document)
    }

    private func entries(_ ir: CompositionIR) -> [String] {
        ir.steps.compactMap { step in
            if case .draw(let call) = step { return call.entry }
            return nil
        }
    }

    func testAcesSceneEndsWithTheToneMapPass() throws {
        let aces = try compose(#"""
        {"schemaVersion":1,"canvas":{"width":64,"height":64,"toneMapping":"aces"},
         "root":{"type":"Group","children":[{"type":"SolidColor","props":{"color":"#336699"}}]}}
        """#)
        XCTAssertEqual(entries(aces).last, "fragment_ToneMapAces")
        if case .draw(let last)? = aces.steps.last { XCTAssertNil(last.targetKey, "the tone map draws to the frame") }

        let linear = try compose(#"""
        {"schemaVersion":1,"canvas":{"width":64,"height":64,"toneMapping":"linear"},
         "root":{"type":"Group","children":[{"type":"SolidColor","props":{"color":"#336699"}}]}}
        """#)
        XCTAssertFalse(entries(linear).contains("fragment_ToneMapAces"))
    }

    /// `enabled` off makes a Glass a pass-through Group: no glass pass, the child still draws.
    func testDisabledGlassDrawsOnlyItsChildren() throws {
        func scene(_ enabled: String) -> String {
            #"""
            {"schemaVersion":1,"canvas":{"width":64,"height":64},"root":{"type":"Group","children":[
              {"type":"Glass","id":"g","props":{"enabled":\#(enabled),"scale":0.5,"shapeType":"circle"},
               "children":[{"type":"SolidColor","props":{"color":"#336699"}}]}]}}
            """#
        }
        let on = try compose(scene("1"))
        let off = try compose(scene("0"))
        let offBool = try compose(scene("false"))
        XCTAssertTrue(entries(on).contains { $0.contains("Glass") }, "an enabled glass draws its glass pass")
        XCTAssertFalse(entries(off).contains { $0.contains("Glass") }, "enabled 0 skips the glass pass")
        XCTAssertFalse(entries(offBool).contains { $0.contains("Glass") }, "enabled false skips the glass pass")
        XCTAssertTrue(entries(off).contains("fragment_SolidColor"), "the child still draws")
    }

    func testLayerTransformAddsAResamplePass() throws {
        let scaled = try compose(#"""
        {"schemaVersion":1,"root":{"type":"Group","children":[
          {"type":"LensDistortion","props":{"transform":{"scale":1.08,"edges":"stretch"}},
           "children":[{"type":"SolidColor","props":{"color":"#336699"}}]}]}}
        """#)
        XCTAssertTrue(entries(scaled).contains("fragment_NodeTransform"))

        let identity = try compose(#"""
        {"schemaVersion":1,"root":{"type":"Group","children":[
          {"type":"LensDistortion","props":{"transform":{"scale":1,"edges":"stretch"}},
           "children":[{"type":"SolidColor","props":{"color":"#336699"}}]}]}}
        """#)
        XCTAssertFalse(entries(identity).contains("fragment_NodeTransform"), "needsTransformation: identity costs nothing")
    }

    func testImageTextureKeepsItsOwnOffsetHandling() throws {
        let image = try compose(#"""
        {"schemaVersion":1,"root":{"type":"Group","children":[
          {"type":"ImageTexture","props":{"url":"/nonexistent.jpg","transform":{"offsetY":0.04,"edges":"stretch"}}}]}}
        """#)
        XCTAssertFalse(entries(image).contains("fragment_NodeTransform"))
    }
}
