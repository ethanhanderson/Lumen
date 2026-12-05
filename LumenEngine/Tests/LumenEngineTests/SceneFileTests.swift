import Foundation
import Metal
import XCTest
@testable import LumenEngine

/// The engine takes a scene file (graph, canvas, `meta`) and an asset folder. It holds no scenes of its own.
final class SceneFileTests: XCTestCase {
    private func decode(_ json: String) throws -> SceneDocument {
        try SceneDocument.decode(json: Data(json.utf8))
    }

    func testMetaDecodes() throws {
        let document = try decode("""
        {"schemaVersion":1,"id":"youtube",
         "meta":{"name":"YouTube Banner","summary":"Channel art.","kind":"still","tags":["social","banner"],"defaultTime":1.5},
         "canvas":{"width":2560,"height":1440},"root":{"type":"SolidColor","props":{"color":"#ff0000"}}}
        """)
        let meta = try XCTUnwrap(document.meta)
        XCTAssertEqual(meta.name, "YouTube Banner")
        XCTAssertEqual(meta.summary, "Channel art.")
        XCTAssertEqual(meta.kind, .still)
        XCTAssertEqual(meta.tags, ["social", "banner"])
        XCTAssertEqual(document.displayName, "YouTube Banner")
        XCTAssertEqual(document.renderKind, .still)
        XCTAssertEqual(document.defaultTime, 1.5)
    }

    func testMissingMetaFallsBack() throws {
        let still = try decode("""
        {"schemaVersion":1,"id":"plain","canvas":{"width":64,"height":64},"root":{"type":"SolidColor"}}
        """)
        XCTAssertNil(still.meta)
        XCTAssertEqual(still.displayName, "plain")
        XCTAssertEqual(still.renderKind, .still)
        XCTAssertEqual(still.defaultTime, 0)

        let timed = try decode("""
        {"schemaVersion":1,"canvas":{"width":64,"height":64,"durationSeconds":8},"meta":{"tags":[]},"root":{"type":"SolidColor"}}
        """)
        XCTAssertEqual(timed.displayName, "Untitled")
        XCTAssertEqual(timed.renderKind, .timed, "a duration above 0 implies timed")

        let live = try decode("""
        {"schemaVersion":1,"id":"clock","meta":{"name":"  ","kind":"live"},"canvas":{"width":64,"height":64},"root":{"type":"SolidColor"}}
        """)
        XCTAssertEqual(live.displayName, "clock", "a blank name falls back to the id")
        XCTAssertEqual(live.renderKind, .live, "meta.kind wins over the canvas")
    }

    func testUnknownKindIsAnError() {
        XCTAssertThrowsError(try decode("""
        {"schemaVersion":1,"id":"x","meta":{"kind":"slideshow"},"root":{"type":"SolidColor"}}
        """))
    }

    func testMetaRoundTrips() throws {
        let document = try Fixtures.document("youtube")
        let again = try SceneDocument.decode(json: JSONEncoder().encode(document))
        XCTAssertEqual(again, document)
        XCTAssertEqual(again.meta?.name, "YouTube Banner")
    }

    /// A scene file and its asset folder render with nothing else: no library, no scene id lookup.
    func testRendersASceneFileWithItsAssetFolder() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let renderer = try ShaderRenderer()
        let document = try renderer.setScene(contentsOf: Fixtures.sceneURL("youtube"), assetDirectory: Fixtures.assets("youtube"))
        XCTAssertEqual(document.meta?.name, "YouTube Banner")
        XCTAssertEqual(renderer.assetDirectory, Fixtures.assets("youtube"))
        XCTAssertTrue(renderer.unknownComponents.isEmpty, "\(renderer.unknownComponents)")
        let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 320, height: 180)))
        XCTAssertTrue(renderer.lastFrameReady, "the photo and shapes loaded from the asset folder")
        XCTAssertTrue(renderer.mediaWarnings.isEmpty, "\(renderer.mediaWarnings)")
        let luminance = frame.pixels.map { 0.2126 * $0.x + 0.7152 * $0.y + 0.0722 * $0.z }
        let mean = luminance.reduce(0, +) / Float(luminance.count)
        XCTAssertGreaterThan(mean, 0.02, "the frame is not empty")
    }

    /// Without the asset folder the same file still loads; its photo and shapes show as gaps.
    func testSceneFileWithoutAssetFolderStillLoads() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let renderer = try ShaderRenderer()
        try renderer.setScene(contentsOf: Fixtures.sceneURL("youtube"))
        XCTAssertNil(renderer.assetDirectory)
        _ = try renderer.renderOffscreen(size: RenderSize(width: 160, height: 90))
    }

    func testPreloadTakesADocument() throws {
        let document = try Fixtures.document("welcome")
        ShaderRenderer.preloadSceneMedia(document: document, assetDirectory: Fixtures.assets("welcome"))
    }
}
