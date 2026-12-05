import CoreGraphics
import Foundation
import ImageIO
import LumenExport
import Synchronization

/// Renders a scene with the export engine and reads the pixels. The logo checks and the logo measuring use it.
enum StillRender {
    /// Renders a scene as an 8-bit sRGB PNG with the export engine, then reads its pixels.
    static func render(_ document: JSONObject, assets: URL, keepAt url: URL? = nil) throws -> RGBImage {
        let data = Data(JSONText.file(.object(document)).utf8)
        let output = url ?? FileManager.default.temporaryDirectory.appending(path: "scenelib-\(UUID().uuidString).png")
        defer { if url == nil { try? FileManager.default.removeItem(at: output) } }
        let canvas = document["canvas"]?.object
        let job = StillJob(scene: .json(data, assetDirectory: assets), output: output,
                           width: Int(canvas?["width"]?.number ?? 1920), height: Int(canvas?["height"]?.number ?? 1080),
                           format: .png8, color: .sRGB)
        _ = try waitFor { try await StillExporter.export(job) }
        return try RGBImage(contentsOf: output)
    }

    /// Runs async export work from this synchronous tool and waits for it.
    private static func waitFor<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let result = Mutex<Swift.Result<T, any Error>?>(nil)
        Task.detached {
            let outcome: Swift.Result<T, any Error>
            do { outcome = .success(try await work()) } catch { outcome = .failure(error) }
            result.withLock { $0 = outcome }
            done.signal()
        }
        done.wait()
        return try result.withLock { $0 }!.get()
    }
}

/// The pixels of an image as 8-bit RGB in sRGB.
struct RGBImage {
    let width: Int, height: Int
    private let bytes: [UInt8]   // RGBA

    init(contentsOf url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ToolError("cannot read the image \(url.path)")
        }
        let width = image.width, height = image.height
        self.width = width
        self.height = height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw ToolError("cannot read the pixels of \(url.path)") }
        bytes = buffer
    }

    /// Red, green and blue at (x, y), with y down from the top.
    func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let index = (y * width + x) * 4
        return (Int(bytes[index]), Int(bytes[index + 1]), Int(bytes[index + 2]))
    }

    /// The grey level of the ITU-R 601 luma, rounded the same way as Pillow's `convert("L")`.
    func luma(_ x: Int, _ y: Int) -> Int {
        let (r, g, b) = rgb(x, y)
        return (r * 19595 + g * 38470 + b * 7471 + 0x8000) >> 16
    }
}
