import Foundation
import Metal
import Testing
@testable import LumenEngine

@Suite("MediaUploads (real Metal device)")
struct MediaUploadsTests {
    @Test("I-REN-6: at most one upload job per key, and the key is free after the job")
    func oneJobPerKey() async throws {
        let uploads = MediaUploads(context: try MetalContext())
        let gate = DispatchSemaphore(value: 0)
        #expect(uploads.start("raster|a") { _ in gate.wait() })
        #expect(!uploads.start("raster|a") { _ in })
        #expect(uploads.start("raster|b") { _ in })   // another key is not blocked by "a"
        gate.signal()
        // The upload queue is concurrent: "a" frees its key a moment after its work returns. Wait for that.
        var freed = false
        for _ in 0..<2000 where !freed {
            freed = uploads.start("raster|a") { _ in }
            if !freed { try await Task.sleep(for: .milliseconds(1)) }
        }
        #expect(freed)
    }

    @Test("uploadBytes keeps the bytes; uploadMipped makes a full mip chain")
    func uploadsKeepTheBytes() throws {
        let uploads = MediaUploads(context: try MetalContext())
        let bytes: [UInt8] = (0..<(4 * 2 * 4)).map { UInt8($0) }
        let texture = try uploads.uploadBytes(bytes, width: 4, height: 2, label: "test")
        var back = [UInt8](repeating: 0, count: bytes.count)
        back.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 4, 2), mipmapLevel: 0)
        }
        #expect(back == bytes)
        let mipped = try uploads.uploadMipped(bytes, width: 4, height: 2, label: "mipped")
        #expect(mipped.mipmapLevelCount == 3)
        #expect(mipped.pixelFormat == .rgba8Unorm)
    }
}
