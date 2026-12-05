import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import LumenExport

/// Defects a contract review found (2026-11-08). Each test fails on the code before its fix.
@Suite("Review regressions")
struct ReviewRegressionTests {
    private func grayScene() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LumenExportTests-\(UUID()).json")
        try Data(##"{"schemaVersion":1,"canvas":{"width":16,"height":16},"root":{"type":"SolidColor","props":{"color":"#808080"}}}"##.utf8).write(to: url)
        return url
    }

    @Test("Throws: an output that cannot be written throws ExportError, not a raw file error")
    func unwritableOutputThrowsExportError() async throws {
        let scene = try grayScene()
        defer { try? FileManager.default.removeItem(at: scene) }
        let output = URL(fileURLWithPath: "/System/LumenExportTests-\(UUID())/still.png")
        await #expect(throws: ExportError.self) {
            _ = try await StillExporter.export(StillJob(scene: .file(scene), output: output, width: 16, height: 16))
        }
    }

    @Test("I4: an EXR still holds linear values (its color space is linear)")
    func exrIsLinear() async throws {
        let scene = try grayScene(), output = FileManager.default.temporaryDirectory.appendingPathComponent("LumenExportTests-\(UUID()).exr")
        defer { try? FileManager.default.removeItem(at: scene); try? FileManager.default.removeItem(at: output) }
        _ = try await StillExporter.export(StillJob(scene: .file(scene), output: output, width: 16, height: 16, format: .exrHalf))
        let source = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // Read one pixel as linear float RGBA.
        var pixel = [Float](repeating: 0, count: 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let drawn = pixel.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 32, bytesPerRow: 16,
                                          space: space, bitmapInfo: info) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        #expect(drawn)
        // sRGB #808080 is 0.216 in linear light; the old code wrote the sRGB-encoded 0.5.
        #expect(abs(pixel[1] - 0.216) < 0.02, "green = \(pixel[1])")
    }
}
