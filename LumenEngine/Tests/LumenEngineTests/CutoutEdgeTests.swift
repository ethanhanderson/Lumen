import CoreGraphics
import Foundation
import ImageIO
import Metal
import Testing
@testable import LumenEngine

/// I-REN-7 at a soft cutout edge. A flat photo with a soft alpha edge over a background of the same colour must
/// stay that colour everywhere. A pass that filters straight alpha, or premultiplies twice, darkens the edge (the
/// black fringe in a speaker's hairline); a pass that fades a premultiplied layer as straight brightens it. Each
/// case puts the cutout through a path that thumbnail scenes use.
@Suite("Cutout edges (real renderer)")
struct CutoutEdgeTests {
    /// A disk of one grey level whose alpha falls from 1 to 0 over `soft` pixels; outside it, fully transparent.
    private static func writeCutout(size: Int, soft: Double, level: UInt8) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cutout-\(UUID().uuidString).png")
        var px = [UInt8](repeating: 0, count: size * size * 4)
        let center = Double(size) / 2
        let radius = Double(size) * 0.3
        for y in 0..<size {
            for x in 0..<size {
                let dx = Double(x) + 0.5 - center, dy = Double(y) + 0.5 - center
                let alpha = min(max((radius - (dx * dx + dy * dy).squareRoot()) / soft + 0.5, 0), 1)
                let o = (y * size + x) * 4
                // Straight bytes (a premultiplied 8-bit source would already carry brighter colour at low alpha).
                // Transparent texels are black, as in a cutout: straight filtering mixes that black into the edge.
                let a = UInt8((alpha * 255).rounded())
                let value = a > 0 ? level : 0
                px[o] = value; px[o + 1] = value; px[o + 2] = value; px[o + 3] = a
            }
        }
        // A transparent corner texel with a random colour makes each fixture new to the decode disk cache (keyed by
        // file content), so the test always measures a fresh decode.
        for channel in 0..<3 { px[channel] = UInt8.random(in: 1...255) }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data(px) as CFData))
        let image = try #require(CGImage(
            width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    /// The lowest and highest colour channel in the frame (linear).
    private func channelRange(_ node: String, hex: String, canvas: Int) throws -> (low: Float, high: Float) {
        let json = """
        {"schemaVersion":1,"canvas":{"width":\(canvas),"height":\(canvas)},"root":{"type":"Group","children":[
          {"type":"SolidColor","id":"bg","props":{"color":"\(hex)"}},
          \(node)
        ]}}
        """
        let renderer = try ShaderRenderer()
        try renderer.setScene(SceneDocument.decode(json: Data(json.utf8)))
        let texture = try renderer.renderOffscreen(size: RenderSize(width: canvas, height: canvas))
        let pixels = try renderer.readLinearPixels(from: texture).pixels
        let low = pixels.map { min($0.x, min($0.y, $0.z)) }.min() ?? 0
        let high = pixels.map { max($0.x, max($0.y, $0.z)) }.max() ?? 0
        return (low, high)
    }

    /// The thumbnail paths: the photo alone, in a Group, in a moved Group (the speaker), graded in a moved Group,
    /// an effect with a transform, and a Group that is faded and wiped.
    private static func cases(url: String, hex: String) -> [(name: String, node: String)] {
        let photo = #"{"type":"ImageTexture","id":"photo","props":{"url":"\#(url)","objectFit":"cover","edges":"transparent"}}"#
        let transform = #""transform":{"anchorX":0.5,"anchorY":1,"offsetX":-0.03,"offsetY":0.05,"rotation":4,"scale":1.218,"edges":"transparent"}"#
        let grade = ##"{"type":"GradientMap","id":"grade","props":{"amount":0.12,"space":"srgb","transparent":false,"stops":[{"color":"\##(hex)","position":0},{"color":"\##(hex)","position":1}]},"children":[\##(photo)]}"##
        return [
            ("photo", photo),
            ("photo in a group", #"{"type":"Group","id":"g","children":[\#(photo)]}"#),
            ("photo in a moved group", #"{"type":"Group","id":"g","props":{\#(transform)},"children":[\#(photo)]}"#),
            ("graded photo in a moved group", #"{"type":"Group","id":"g","props":{\#(transform)},"children":[\#(grade)]}"#),
            ("moved effect", #"{"type":"GradientMap","id":"m","props":{"amount":0,"transparent":false,\#(transform)},"children":[\#(photo)]}"#),
            ("faded, wiped group in a group", #"{"type":"Group","id":"outer","children":[{"type":"Group","id":"g","props":{"opacity":0.6,"wipe":{"position":0.4,"angle":30,"feather":40},\#(transform)},"children":[\#(photo)]}]}"#),
        ]
    }

    @Test("I-REN-7: a soft cutout edge over its own colour keeps that colour",
          arguments: [(256, 1.5), (512, 1.5), (256, 6.0)])
    func softEdgeKeepsItsColour(size: Int, soft: Double) throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        // White catches darkening; mid grey catches darkening and brightening.
        for (level, hex) in [(UInt8(255), "#ffffff"), (UInt8(128), "#808080")] {
            let url = try Self.writeCutout(size: size, soft: soft, level: level)
            defer { try? FileManager.default.removeItem(at: url) }
            // A 512 photo on a 200 canvas is minified (decode resample and mips); a 256 photo, slightly reduced.
            for item in Self.cases(url: url.path, hex: hex) {
                let range = try channelRange(item.node, hex: hex, canvas: 200)
                let name = "\(item.name) (\(hex), photo \(size), edge \(soft) px)"
                #expect(range.high - range.low < 0.01, "\(name): channels \(range.low) to \(range.high)")
            }
        }
    }

    /// I-REN-7 for every component: run over a soft grey cutout with its default props, its layer is valid
    /// premultiplied colour. A pass that writes straight colour leaves bright colour where alpha is near 0.
    @Test("I-REN-7: every component writes premultiplied colour over a soft cutout")
    func everyComponentWritesPremultiplied() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = try Self.writeCutout(size: 256, soft: 6, level: 200)
        defer { try? FileManager.default.removeItem(at: url) }
        let photo = #"{"type":"ImageTexture","id":"photo","props":{"url":"\#(url.path)","objectFit":"cover"}}"#
        var checked = 0
        for record in ComponentRegistry.records {
            let name = record.name
            var children = SceneComposer.readsChild(type: name) ? [photo] : []
            // InkFringe lays its last child over the ones before it.
            if name == "InkFringe" { children.insert(##"{"type":"SolidColor","id":"under","props":{"color":"#00000000"}}"##, at: 0) }
            let node = children.isEmpty
                ? #"{"type":"\#(name)","id":"c"}"#
                : #"{"type":"\#(name)","id":"c","children":[\#(children.joined(separator: ","))]}"#
            let json = #"{"schemaVersion":1,"canvas":{"width":160,"height":160},"root":{"type":"Group","children":[\#(node)]}}"#
            let renderer = try ShaderRenderer()
            try renderer.setScene(SceneDocument.decode(json: Data(json.utf8)))
            let pixels = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 160, height: 160))).pixels
            // Premultiplied: no channel above alpha times the HDR headroom the passes use (8), and none where alpha is 0.
            let worst = pixels.map { p in max(p.x, max(p.y, p.z)) - max(p.w, 0) * 8 }.max() ?? 0
            let emptyColour = pixels.filter { $0.w < 0.0005 }.map { max(abs($0.x), max(abs($0.y), abs($0.z))) }.max() ?? 0
            #expect(worst <= 0.002, "\(name): a channel exceeds 8 x alpha by \(worst)")
            #expect(emptyColour <= 0.002, "\(name): colour \(emptyColour) where alpha is 0")
            checked += 1
        }
        #expect(checked == ComponentRegistry.records.count)
    }
}
