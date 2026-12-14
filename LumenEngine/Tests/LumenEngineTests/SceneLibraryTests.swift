import Foundation
import Metal
import XCTest
@testable import LumenEngine

/// The Live and Service plates (Tools/SceneLibrary/build_motion_scenes.py) and text orientation.
final class SceneLibraryTests: XCTestCase {
    private func nodes(_ node: SceneNode) -> [SceneNode] {
        [node] + (node.children ?? []).flatMap(nodes)
    }

    private func string(_ node: SceneNode, _ key: String) -> String? {
        if case .string(let value) = node.props?[key] { return value }
        return nil
    }

    /// The scene with its bare file names resolved in its own asset folder.
    private func resolved(_ scene: Fixtures.AppScene) -> SceneDocument {
        scene.document.resolvingFiles(in: scene.assets)
    }

    func testLiveAndServicePlatesHavePhotosAndMarks() throws {
        for category in ["live", "services"] {
            let scenes = try Fixtures.appScenes(folder: "ncbf", category: category)
            XCTAssertFalse(scenes.isEmpty)
            for scene in scenes {
                let all = nodes(scene.document.root)
                let photos = all.filter { $0.type == "ImageTexture" }
                let marks = all.filter { $0.type == "Glass" }
                if scene.id == "series" {
                    XCTAssertEqual(photos.count, 1, "series: one cover photo")
                    XCTAssertNil(scene.document.timeline, "series is a still plate")
                } else {
                    XCTAssertGreaterThanOrEqual(photos.count, 4, "\(scene.id): the whole photo set")
                    XCTAssertNotNil(scene.document.timeline, "\(scene.id): photo timeline")
                }
                XCTAssertGreaterThanOrEqual(marks.count, 2, "\(scene.id): glass marks")
                let own = nodes(resolved(scene).root)
                let files = own.filter { $0.type == "ImageTexture" }.compactMap { string($0, "url") }
                    + own.filter { $0.type == "Glass" }.compactMap { string($0, "shapeSdfUrl") }
                XCTAssertEqual(files.count, photos.count + marks.compactMap({ string($0, "shapeSdfUrl") }).count)
                for url in files {
                    XCTAssertTrue(FileManager.default.fileExists(atPath: url), "\(scene.id): missing \(url)")
                }
                XCTAssertTrue(all.contains { $0.type == "LensDistortion" }, "\(scene.id): lens")
                XCTAssertTrue(all.contains { $0.type == "FilmStock" }, "\(scene.id): film stock")
            }
        }
    }

    /// Social banners name a photo. The file must be in the scene's asset folder, and the decoder must read it.
    func testBrandingPhotosLoad() throws {
        let scenes = try Fixtures.appScenes(folder: "ncbf", category: "social")
        XCTAssertFalse(scenes.isEmpty)
        var photos = 0
        for scene in scenes {
            for url in nodes(resolved(scene).root).filter({ $0.type == "ImageTexture" }).compactMap({ string($0, "url") }) {
                photos += 1
                XCTAssertTrue(FileManager.default.fileExists(atPath: url), "\(scene.id): missing \(url)")
                XCTAssertTrue(url.hasPrefix(scene.assets.path), "\(scene.id): \(url)")
                switch MediaByteCache.shared.fetchImage(urlString: url, maxEdge: 64, wait: true) {
                case .ready(let image):
                    XCTAssertGreaterThan(image.width, 0, scene.id)
                    XCTAssertGreaterThan(image.height, 0, scene.id)
                default:
                    XCTFail("\(scene.id) did not decode \(url)")
                }
            }
        }
        XCTAssertEqual(photos, 5, "sermon, youtube, facebook, x, rumble")
    }

    /// Every scene file of folder `ncbf` has a display name and a render kind that matches its category media (`image` is still, `video` is video, other media are timed).
    func testAppSceneFilesHaveMeta() throws {
        for scene in try Fixtures.allNCBFScenes() {
            let meta = try XCTUnwrap(scene.document.meta, scene.id)
            XCTAssertFalse((meta.name ?? "").isEmpty, scene.id)
            let expected: SceneMeta.Kind = scene.media == "image" ? .still : scene.media == "video" && scene.document.audio != nil ? .video : .timed
            XCTAssertEqual(scene.document.renderKind, expected, scene.id)
        }
    }

    /// A bare name resolves in the scene's own folder (`Shapes/`, `Photos/`). A `.bin` name finds the `.svg`.
    /// A name the folder does not have, and a path with a folder, stay as written.
    func testBareNamesResolveInTheSceneAssetFolder() throws {
        let folder = Fixtures.assets("welcome")
        let node = SceneNode(type: "Group", children: [
            SceneNode(type: "ImageTexture", props: ["url": .string("golden-hazy-mountain-range.jpg")]),
            SceneNode(type: "Glass", props: ["shapeSdfUrl": .string("46.bin")]),
            SceneNode(type: "Glass", props: ["shapeSdfUrl": .string("not-here.svg")]),
            SceneNode(type: "ImageTexture", props: ["url": .string("/no/such/folder/a.jpg")]),
        ])
        var document = SceneDocument(root: node)
        document = document.resolvingFiles(in: folder)
        let kids = try XCTUnwrap(document.root.children)
        XCTAssertEqual(kids[0].props?["url"], .string(folder.path + "/Photos/golden-hazy-mountain-range.jpg"))
        XCTAssertEqual(kids[1].props?["shapeSdfUrl"], .string(folder.path + "/Shapes/46.svg"))
        XCTAssertEqual(kids[2].props?["shapeSdfUrl"], .string("not-here.svg"))
        XCTAssertEqual(kids[3].props?["url"], .string("/no/such/folder/a.jpg"))
        switch MediaByteCache.shared.fetchImage(urlString: folder.path + "/Photos/golden-hazy-mountain-range.jpg", maxEdge: 64, wait: true) {
        case .ready(let image): XCTAssertGreaterThan(image.width, 0)
        default: XCTFail("the scene photo did not load")
        }
    }

    /// A "T" has more ink in its top half. Upside-down text puts the ink at the bottom.
    func testTextIsUpright() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let json = """
        {"schemaVersion":1,"id":"t","canvas":{"width":256,"height":256},
         "root":{"type":"Group","id":"root","children":[
           {"type":"SolidColor","id":"bg","props":{"color":"#000000"}},
           {"type":"Text","id":"t","props":{"text":"T","color":"#ffffff","fontSize":0.5,"fontFamily":"Helvetica-Bold"}}]}}
        """
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 256, height: 256)))
        var rows: [Float] = Array(repeating: 0, count: frame.height)
        for y in 0..<frame.height {
            for x in 0..<frame.width { rows[y] += frame.pixels[y * frame.width + x].x }
        }
        guard let first = rows.firstIndex(where: { $0 > 1 }), let last = rows.lastIndex(where: { $0 > 1 }) else {
            return XCTFail("no text was drawn")
        }
        let middle = (first + last) / 2
        let top = rows[first...middle].reduce(0, +)
        let bottom = rows[(middle + 1)...last].reduce(0, +)
        XCTAssertGreaterThan(top, bottom * 1.3, "the T bar must be at the top (row 0 is the top)")
    }
}
