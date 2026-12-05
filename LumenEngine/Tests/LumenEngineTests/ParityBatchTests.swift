import CoreGraphics
import ImageIO
import XCTest
@testable import LumenEngine

final class ParityBatchTests: XCTestCase {
    private let names: [String] = {
        let skip: Set<String> = [
            "Bloom", "ChromaticAberration", "Defocus", "DropShadow", "FilmGrain", "FilmStock", "Glass", "Glow", "GradientMap", "Group", "Halation",
            "ImageTexture", "LensDistortion", "Line", "Paper", "Saturation", "Smudge", "SolidColor", "Text",
            "TextTexture", "Vibrance", "Warp", "Watercolor", "WaveWarp"
        ]
        return ShaderRenderer.componentCatalog
            .map(\.name)
            .filter { $0.first.map { "ABCDEF".contains($0) } == true }
            .filter { !skip.contains($0) }
            .sorted()
    }()

    private let namesSZ: [String] = {
        let skip: Set<String> = [
            "Bloom", "ChromaticAberration", "Defocus", "DropShadow", "FilmGrain", "FilmStock", "Glass", "Glow", "GradientMap", "Group", "Halation",
            "ImageTexture", "LensDistortion", "Line", "Paper", "Saturation", "Smudge", "SolidColor", "Text",
            "TextTexture", "Vibrance", "Warp", "Watercolor", "WaveWarp"
        ]
        return ShaderRenderer.componentCatalog
            .map(\.name)
            .filter { $0.first.map { "STUVWXYZ".contains($0) } == true }
            .filter { !skip.contains($0) }
            .sorted()
    }()

    func testRenderShardSZ() throws {
        let renderer = try ShaderRenderer()
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("shader-parity", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        for name in namesSZ {
            for time in [0.0, 0.5, 1.0] {
                renderer.setTime(time)
                try renderer.setScene(json: sceneJSON(shader: name))
                let tex = try renderer.renderOffscreen(size: RenderSize(width: 256, height: 256))
                let frame = try renderer.readLinearPixels(from: tex)
                let path = outDir.appendingPathComponent("\(name)-t\(time)-metal.png")
                try writePNG(frame, to: path)
            }
        }
    }

    func testRenderShardAF() throws {
        let renderer = try ShaderRenderer()
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("shader-parity", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        for name in names {
            for time in [0.0, 0.5, 1.0] {
                renderer.setTime(time)
                try renderer.setScene(json: sceneJSON(shader: name))
                let tex = try renderer.renderOffscreen(size: RenderSize(width: 256, height: 256))
                let frame = try renderer.readLinearPixels(from: tex)
                let path = outDir.appendingPathComponent("\(name)-t\(time)-metal.png")
                try writePNG(frame, to: path)
            }
        }
    }

    private func sceneJSON(shader: String) -> Data {
        let json = """
        {"schemaVersion":1,"root":{"type":"\(shader)","children":[{"type":"LinearGradient","props":{"colorA":"#1a3a5c","colorB":"#e8c872","angle":32}}]}}
        """
        return Data(json.utf8)
    }

    private func writePNG(_ frame: FrameReadback, to url: URL) throws {
        var bytes = [UInt8](repeating: 0, count: frame.width * frame.height * 4)
        for index in 0..<frame.pixels.count {
            let pixel = frame.pixels[index]
            bytes[index * 4] = encode(pixel.x)
            bytes[index * 4 + 1] = encode(pixel.y)
            bytes[index * 4 + 2] = encode(pixel.z)
            bytes[index * 4 + 3] = encode(pixel.w)
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &bytes,
            width: frame.width,
            height: frame.height,
            bitsPerComponent: 8,
            bytesPerRow: frame.width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage() else {
            throw NSError(domain: "ParityBatch", code: 1)
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "ParityBatch", code: 2)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "ParityBatch", code: 3)
        }
    }

    private func encode(_ linear: Float) -> UInt8 {
        guard linear.isFinite else { return 0 }
        let encoded = WorkingColor.linearToSRGB(linear)
        return UInt8(min(max(encoded * 255 + 0.5, 0), 255))
    }
}
