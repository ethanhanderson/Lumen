import Foundation
import Testing
@testable import LumenEngine

@Suite("Media decode size and caches")
struct MediaCacheTests {
    @Test("I-REN-8: one rule gives the decode size", arguments: [
        (0, 1920, 2304), (0, 2160, 2560), (0, 3840, 4352), (0, 0, 0), (512, 3840, 512), (64, 0, 64)
    ])
    func decodeSize(requested: Int, canvasLongEdge: Int, expected: Int) {
        #expect(MediaDecodeSize.maxEdge(requested: requested, canvasLongEdge: canvasLongEdge) == expected)
    }

    /// Two copies of one fixture photo in a temporary folder, as two scenes keep the same photo.
    private func twoCopies() throws -> (URL, URL) {
        let source = Fixtures.root.appendingPathComponent("assets/supper/Photos/green-hill-sea-cliffs.jpg")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lumen-media-cache-tests", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = folder.appendingPathComponent("a.jpg"), second = folder.appendingPathComponent("b.jpg")
        for copy in [first, second] where !FileManager.default.fileExists(atPath: copy.path) {
            try FileManager.default.copyItem(at: source, to: copy)
        }
        return (first, second)
    }

    @Test("I-REN-9: a photo from the cache has the bytes of a decode, and copies of a file share one decode")
    func cachedPhotoIsTheDecode() throws {
        let (first, second) = try twoCopies()
        let decoded = try #require(MediaByteCache.freshDecode(at: first, maxEdge: 96))
        guard case .ready(let a) = MediaByteCache.shared.fetchImage(urlString: first.path, maxEdge: 96, wait: true),
              case .ready(let b) = MediaByteCache.shared.fetchImage(urlString: second.path, maxEdge: 96, wait: true) else {
            Issue.record("the fixture photo did not load")
            return
        }
        #expect(a.width == decoded.width && a.height == decoded.height)
        #expect(a.rgba == decoded.rgba)
        #expect(a === b, "two paths with the same file content share one decoded photo")

        // The entry on disk holds the same bytes.
        MediaDiskCache.flush()
        let hash = MediaDiskCache.hash(try Data(contentsOf: first))
        let name = MediaDiskCache.name(contentHash: hash, settings: "premul96", kind: "img")
        let stored = try #require(MediaDiskCache.read(name, bytesPerPixel: 4))
        #expect(stored.width == decoded.width && stored.height == decoded.height)
        #expect(stored.payload.elementsEqual(decoded.rgba))
    }

    @Test("A name with no disk entry is a miss")
    func missingEntryIsAMiss() throws {
        #expect(MediaDiskCache.read("no-such-entry.img", bytesPerPixel: 4) == nil)
    }
}
