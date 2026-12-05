import Foundation
import LumenComponents
import LumenEdit
import Testing
@testable import LumenControl
@testable import LumenStore

// Decoders, text forms, the picture geometry and the page turns of `organize` for the page commands.
@Suite("PageDecodingAndText")
struct PageDecodingTests {
    @Test("page.get: no key lists the pages; a bad key is a badRequest")
    func pageGet() throws {
        #expect(try Decoders.pageGet(.object([:])) == .getPage(key: nil))
        #expect(try Decoders.pageGet(.object(["key": .string("lib/c")])) == .getPage(key: "lib/c"))
        for bad in ["lib", "lib/", "/c", "Lib/c", "lib/c/d"] {
            #expect(throws: ControlFailure.self) { try Decoders.pageGet(.object(["key": .string(bad)])) }
        }
        #expect(throws: ControlFailure.self) { try Decoders.pageGet(.object(["other": .string("x")])) }
    }

    @Test("page.show and page.render: keys, maxEdge default and range")
    func showAndRender() throws {
        #expect(try Decoders.pageShow(.object(["key": .string("lib/c")])) == .showPage(key: "lib/c"))
        #expect(throws: ControlFailure.self) { try Decoders.pageShow(.object([:])) }
        #expect(try Decoders.pageRender(.object(["key": .string("lib/c")])) == .renderPage(key: "lib/c", maxEdge: 1024))
        #expect(try Decoders.pageRender(.object(["key": .string("lib/c"), "maxEdge": .number(512), "out": .string("x.png")])) == .renderPage(key: "lib/c", maxEdge: 512))
        #expect(throws: ControlFailure.self) { try Decoders.pageRender(.object(["key": .string("lib/c"), "maxEdge": .number(8)])) }
    }

    @Test("the CLI flag --out reaches the decoder")
    func cliFlags() throws {
        let renderCommand = try #require(CommandTable.command(named: "page.render"))
        let render = try CommandInput.parse(["--key", "lib/c", "--maxEdge", "300", "--out", "/tmp/p.png"], for: renderCommand)
        #expect(render.out == "/tmp/p.png")
        #expect(try renderCommand.decode(render.input) == .renderPage(key: "lib/c", maxEdge: 300))
        #expect(throws: ControlFailure.self) { try CommandInput.parse(["--key", "lib/c", "--out", "x.png"], for: try #require(CommandTable.command(named: "page.show"))) }
    }

    @Test("the JSON and text forms of the page responses")
    func renderForms() throws {
        let page = testPage()
        let json = CommandTable.render(.page(page), format: .json)
        #expect(json.contains("\"digest\":\"00000000000000a1\""))
        #expect(!json.contains("isPlaced"))
        let text = CommandTable.render(.page(page), format: .text)
        #expect(text.contains("lib/c") && text.contains("digest 00000000000000a1") && text.contains("lib/poster") && !text.contains("PLACED"))
        let summary = PageSummary(key: "lib/c", library: "lib", name: "Posters", media: .image, frameCount: 1, digest: testPageDigest)
        #expect(CommandTable.render(.pages([summary]), format: .json).hasPrefix("{\"pages\":[{"))
        #expect(CommandTable.render(.pages([summary]), format: .text).contains("lib/c"))
        #expect(CommandTable.render(.pages([]), format: .text) == "no pages")
        #expect(CommandTable.render(.shown(.page("lib/c")), format: .json).hasPrefix("{\"shown\":"))
        #expect(CommandTable.render(.shown(.page("lib/c")), format: .text) == "showing page lib/c")
        let image = ControlResponse.pageImage(png: Data([1, 2, 3]), width: 40, height: 30, digest: testPageDigest)
        #expect(CommandTable.render(image, format: .json).contains("\"png_base64\":\"AQID\""))
        #expect(CommandTable.render(image, format: .text) == "page image 40x30, digest 00000000000000a1, 3 bytes of PNG (not shown as text; use --format json or --out)")
    }

    @Test("PagePicture: the longer edge is min(maxEdge, bounds long edge), the frames are never enlarged")
    func pictureLayout() {
        let bounds = FrameRect(x: 100, y: 50, width: 2000, height: 1000)
        let small = PagePicture.layout(bounds: bounds, maxEdge: 500)
        #expect(max(small.width, small.height) == 500)
        #expect(small.height < small.width)
        let large = PagePicture.layout(bounds: bounds, maxEdge: 4096)
        #expect(max(large.width, large.height) == 2000)
        #expect(large.scale < 1)
        let rect = small.pixelRect(of: FrameRect(x: 100, y: 50, width: 2000, height: 1000))
        #expect(rect.x == small.pad * small.scale && rect.y == rect.x)
        #expect(rect.maxX <= Double(small.width) && rect.maxY <= Double(small.height))
    }

    @Test("a move between two pages tells the canvas of the page that lost the frame, then of the page that got it")
    func moveAcrossPages() async {
        let canvas = RecordingCanvas(view: .page(testPageKey), frames: [testRef])
        let service = makeLocalService(store: RecordingStore(), canvas: canvas)
        var events = service.events().makeAsyncIterator()
        guard case .organized = await service.run(.organize(.move(testRef, category: "other", index: nil))) else { Issue.record("expected organized"); return }
        guard case .sceneChanged = await events.next() else { Issue.record("expected sceneChanged"); return }
        guard case .pageChanged = await events.next() else { Issue.record("expected pageChanged"); return }
        guard case .pageChanged = await events.next() else { Issue.record("expected a second pageChanged"); return }
        #expect(canvas.changedPages.withLock { $0 }.count == 2)
    }

    @Test("a move inside one page takes one page turn (no hang) and announces one page")
    func moveInsideOnePage() async {
        let canvas = RecordingCanvas(view: .page(testPageKey), frames: [testRef])
        let service = makeLocalService(store: RecordingStore(), canvas: canvas)
        guard case .organized = await service.run(.organize(.move(testRef, category: "c", index: 0))) else { Issue.record("expected organized"); return }
        #expect(canvas.changedPages.withLock { $0 }.count == 1)
    }

    @Test("a delete calls closed, then pageChanged")
    func deleteOrder() async {
        let trace = CallTrace()
        let canvas = RecordingCanvas(view: .page(testPageKey), frames: [testRef], trace: trace)
        let service = makeLocalService(store: RecordingStore(trace: trace), canvas: canvas)
        _ = await service.run(.organize(.delete(testRef)))
        #expect(canvas.closedRefs.withLock { $0 } == [testRef])
        #expect(canvas.changedPages.withLock { $0 }.count == 1)
        #expect(trace.log == ["page", "canvas"])
    }

    @Test("page.render of a page with no frame is invalid; page.get of a malformed key is a badRequest")
    func emptyPageAndBadKey() async {
        let store = RecordingStore()
        store.pageState.withLock { $0.frames = []; $0.bounds = nil }
        let service = makeLocalService(store: store, canvas: nil)
        guard case .failure(let empty) = await service.run(.renderPage(key: testPageKey, maxEdge: 64)) else { Issue.record("expected failure"); return }
        #expect(empty.code == .invalid)
        guard case .failure(let bad) = await service.run(.getPage(key: "nonsense")) else { Issue.record("expected failure"); return }
        #expect(bad.code == .badRequest)
    }
}
