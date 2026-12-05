import Foundation
import Testing
@testable import LumenEngine

/// The `wipe` prop on any non-root node (I-CMP-WIPE).
@Suite("Linear wipe")
struct WipeTests {
    private func scene(_ wipe: String) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":64,"height":32},"root":{"type":"Group","children":[
          {"type":"SolidColor","id":"bg","props":{"color":"#000000"}},
          {"type":"Group","id":"top","props":{\(wipe)},"children":[
            {"type":"SolidColor","id":"fg","props":{"color":"#ffffff"}}]}]}}
        """
    }

    private func compose(_ json: String) throws -> CompositionIR {
        try SceneComposer.compose(SceneDocument.decode(json: Data(json.utf8)))
    }

    private func entries(_ ir: CompositionIR) -> [String] {
        ir.steps.compactMap { step in
            if case .draw(let call) = step { return call.entry }
            return nil
        }
    }

    private func wipe(_ position: Double, angle: Double = 0, feather: Double = 2) -> String {
        "\"wipe\":{\"position\":\(position),\"angle\":\(angle),\"feather\":\(feather)}"
    }

    private func render(_ props: String) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(SceneDocument.decode(json: Data(scene(props).utf8)))
        renderer.setTime(0)
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 64, height: 32)))
    }

    @Test("position 0 adds no step, 0.5 adds one fragment_LinearWipe step, 1 drops the node")
    func steps() throws {
        let none = entries(try compose(scene("")))
        let zero = entries(try compose(scene(wipe(0))))
        let half = entries(try compose(scene(wipe(0.5))))
        let full = entries(try compose(scene(wipe(1))))
        #expect(zero == none)
        #expect(half.filter { $0 == "fragment_LinearWipe" }.count == 1)
        #expect(half.count == none.count + 1)
        #expect(!full.contains("fragment_LinearWipe"))
        #expect(full.count < none.count)
    }

    @Test("angle 0, position 0.5: the left is wiped and the right is kept")
    func leftWiped() throws {
        let frame = try render(wipe(0.5))
        func at(_ x: Int) -> Float { frame.pixels[16 * 64 + x].x }
        #expect(at(8) < 0.01 && at(15) < 0.01, "left quarter \(at(8))")
        #expect(at(48) > 0.99 && at(60) > 0.99, "right quarter \(at(48))")
    }

    @Test("angle 180 mirrors the wipe")
    func mirrored() throws {
        let frame = try render(wipe(0.5, angle: 180))
        func at(_ x: Int) -> Float { frame.pixels[16 * 64 + x].x }
        #expect(at(8) > 0.99 && at(15) > 0.99, "left quarter \(at(8))")
        #expect(at(48) < 0.01 && at(60) < 0.01, "right quarter \(at(48))")
    }

    @Test("feather softens the edge")
    func feathered() throws {
        let hard = try render(wipe(0.5, feather: 0.001))
        let soft = try render(wipe(0.5, feather: 16))
        let hardMid = hard.pixels[16 * 64 + 31].x
        let softMid = soft.pixels[16 * 64 + 31].x
        #expect(softMid > 0.01 && softMid < 0.99, "soft middle column \(softMid)")
        #expect(hardMid < 0.01 || hardMid > 0.99, "hard middle column \(hardMid)")
        #expect(soft.pixels[16 * 64 + 4].x < 0.01 && soft.pixels[16 * 64 + 60].x > 0.99)
    }
}
