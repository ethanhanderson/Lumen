import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import LumenEngine
import Testing
@testable import LumenExport

/// A 64×64 scene: a black ground under a red layer (`top`). The canvas background is red too.
func layeredScene(fps: Double = 30, toneMapping: String = "linear", topOpacity: Double = 1) -> Data {
    Data("""
    {"schemaVersion":1,"id":"layered","meta":{"name":"Layered","defaultTime":0.25},
     "canvas":{"width":64,"height":64,"fps":\(fps),"durationSeconds":2.0,"background":"#ff0000","toneMapping":"\(toneMapping)"},
     "root":{"type":"Group","id":"root","children":[
       {"type":"SolidColor","id":"ground","props":{"color":"#000000"}},
       {"type":"SolidColor","id":"top","props":{"color":"#ff0000","opacity":\(topOpacity)}}]}}
    """.utf8)
}

/// A scene with nothing opaque: one layer at half opacity over a transparent background.
func translucentScene() -> Data {
    Data("""
    {"schemaVersion":1,"canvas":{"width":64,"height":64,"fps":30,"toneMapping":"linear"},
     "root":{"type":"Group","id":"root","children":[
       {"type":"SolidColor","id":"veil","props":{"color":"#3080ff","opacity":0.5}}]}}
    """.utf8)
}

func scratchURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("LumenExportTests-\(UUID().uuidString)-\(name)")
}

/// The RGBA8 pixel at the center of an image file, after ImageIO decodes it into sRGB.
func centerPixel(_ url: URL) throws -> [UInt8] {
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(CGContext(data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8,
                                         bytesPerRow: image.width * 4, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let offset = ((image.height / 2) * image.width + image.width / 2) * 4
    return Array(pixels[offset..<offset + 4])
}

@Suite("Still options", .serialized)
struct StillOptionTests {
    /// Ported from the engine's `testStillPNG16ExactSizeTagAndDeterminism`.
    @Test func stillPNG16ExactSizeTagAndDeterminismI4() async throws {
        let first = scratchURL("a.png"), second = scratchURL("b.png")
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let report = try await StillExporter.export(StillJob(scene: libraryScene("youtube"), output: first, width: 320, height: 180))
        #expect(report.width == 320 && report.format == .png16)
        let source = try #require(CGImageSourceCreateWithURL(first as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 320)
        #expect(properties[kCGImagePropertyPixelHeight] as? Int == 180)
        #expect(properties[kCGImagePropertyDepth] as? Int == 16)
        #expect(properties[kCGImagePropertyProfileName] as? String == "Display P3")
        _ = try await StillExporter.export(StillJob(scene: libraryScene("youtube"), output: second, width: 320, height: 180))
        #expect(try Data(contentsOf: first) == Data(contentsOf: second), "same options give the same bytes")
    }

    /// Ported from the engine's `testStillOptionValidation`.
    @Test func stillOptionValidation() {
        let url = scratchURL("never.png"), scene = SceneSource.json(layeredScene())
        #expect(throws: ExportError.self) { try StillJob(scene: scene, output: url, width: 100, height: 100, format: .jpeg, alpha: true).validate() }
        #expect(throws: ExportError.self) { try StillJob(scene: scene, output: url, width: 100, height: 100, color: .linearDisplayP3).validate() }
        #expect(throws: ExportError.self) { try StillJob(scene: scene, output: url, width: 8, height: 100).validate() }
        #expect(throws: ExportError.self) { try StillJob(scene: scene, output: url, width: 8192, height: 100, supersample: 4).validate() }
        #expect(throws: ExportError.self) { try StillJob(scene: scene, output: url, width: 100, height: 100, scale: 5).validate() }
        #expect(throws: Never.self) { try StillJob(scene: scene, output: url, width: 100, height: 100, format: .exrHalf, color: .linearDisplayP3).validate() }
        #expect(ExportError.options("x").exitCode == 1 && ExportError.render("x").exitCode == 2)
        #expect(ExportError.cancelled.exitCode == 3 && ExportError.notALoop("x").exitCode == 4)
    }

    /// I4: each still format writes its bit depth and names its `StillColor` in the file.
    @Test(arguments: [
        (StillFormat.png8, StillColor.displayP3, 8, "Display P3"),
        (.png16, .sRGB, 16, "sRGB"),
        (.tiff16, .displayP3, 16, "Display P3"),
        (.tiff16f, .linearDisplayP3, 16, "Linear"),
        (.exrHalf, .linearDisplayP3, 16, nil),
        (.heif10, .displayP3, 10, "Display P3"),
        (.jpeg, .sRGB, 8, "sRGB"),
    ] as [(StillFormat, StillColor, Int, String?)])
    func everyStillFormatWritesItsDepthAndColorI4(format: StillFormat, color: StillColor, depth: Int, profile: String?) async throws {
        let url = scratchURL("still.\(format.rawValue)")
        defer { try? FileManager.default.removeItem(at: url) }
        let report = try await StillExporter.export(StillJob(scene: .json(layeredScene()), output: url, width: 32, height: 32,
                                                             scale: 2, format: format, color: color, supersample: 2))
        #expect(report.width == 64 && report.height == 64)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 64)
        #expect(properties[kCGImagePropertyDepth] as? Int == depth, "\(properties)")
        if let profile {
            let name = properties[kCGImagePropertyProfileName] as? String ?? ""
            #expect(name.contains(profile), "\(format): profile \(name)")
        }
    }

    /// I9: a hidden node is absent from the frame, and the scene file does not change.
    @Test func sceneEditHideRemovesANodeI9() async throws {
        let scene = scratchURL("layered.json"), shown = scratchURL("shown.png"), hidden = scratchURL("hidden.png")
        defer { for url in [scene, shown, hidden] { try? FileManager.default.removeItem(at: url) } }
        try layeredScene().write(to: scene)
        _ = try await StillExporter.export(StillJob(scene: .file(scene), output: shown, width: 64, height: 64, format: .png8))
        _ = try await StillExporter.export(StillJob(scene: .file(scene), output: hidden, width: 64, height: 64, format: .png8,
                                                    edits: SceneEdit.hide(["top"])))
        let red = try centerPixel(shown), dark = try centerPixel(hidden)
        #expect(red[0] > 200 && red[1] < 40, "\(red)")
        #expect(dark[0] < 40 && dark[1] < 40 && dark[2] < 40, "\(dark)")
        #expect(try Data(contentsOf: scene) == layeredScene())
        #expect(SceneEdit.hide(["a", "b"]) == [SceneEdit(name: "opacity", value: .number(0), nodeID: "a"),
                                                SceneEdit(name: "opacity", value: .number(0), nodeID: "b")])
        await #expect(throws: ExportError.self) {
            _ = try await StillExporter.export(StillJob(scene: .file(scene), output: hidden, width: 64, height: 64,
                                                        edits: SceneEdit.hide(["no-such-node"])))
        }
    }

    /// A `.json` source renders like a file, and `defaults()` reads the scene's canvas and meta.
    @Test func jsonSourceRendersAndDefaultsReadTheScene() async throws {
        let url = scratchURL("json.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let report = try await StillExporter.export(StillJob(scene: .json(layeredScene()), output: url, width: 64, height: 64))
        #expect(report.width == 64 && FileManager.default.fileExists(atPath: url.path))

        let defaults = try SceneSource.json(layeredScene(fps: 60, toneMapping: "aces")).defaults()
        #expect(defaults.width == 64 && defaults.height == 64 && defaults.fps == 60 && defaults.duration == 2)
        #expect(defaults.acesToneMap && defaults.kind == .timed && defaults.defaultTime == 0.25 && defaults.name == "Layered")
        // sRGB red in linear Display P3, the engine's conversion.
        #expect(abs(defaults.background.x - 0.8224621) < 1e-5 && abs(defaults.background.y - 0.0331941) < 1e-5)
        #expect(abs(defaults.background.z - 0.0170827) < 1e-5 && defaults.background.w == 1)
        #expect(throws: ExportError.self) { try SceneSource.json(Data("{".utf8)).defaults() }
    }
}
