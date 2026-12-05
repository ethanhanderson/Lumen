import Foundation
import LumenComponents
import LumenEdit
import Testing
@testable import LumenControl
@testable import LumenStore

// Contract tests of the page commands. Every request that changes a page takes the page gate turn and runs
// store change, `store.page`, `canvas.pageChanged`, events ((`PageHandlers.inPageTurns`)). The handlers are stubs (`fatalError`), so the tests that run them trap until the
// handlers exist. They compile now and fix the contract.
@Suite("PageCommands")
struct PageCommandTests {
    @Test("I-APP-CTL-1: the table has page.get, page.show and page.render with object schemas, and no command that moves a frame")
    func tableHasThePageCommands() throws {
        let expected = ["page.get": "lumen_get_page", "page.show": "lumen_show_page", "page.render": "lumen_render_page"]
        for (name, tool) in expected {
            let command = try #require(CommandTable.command(named: name))
            #expect(command.toolName == tool)
            #expect(!command.cliOnly)
            guard case .object(let schema) = command.inputSchema, schema["type"] == .string("object"), case .object = schema["properties"] else {
                Issue.record("\(name): inputSchema is not an object schema")
                continue
            }
        }
        #expect(CommandTable.command(named: "page.get")?.readOnly == true)
        #expect(CommandTable.command(named: "page.arrange") == nil)
        #expect(CommandTable.all.allSatisfy { !$0.toolName.contains("arrange") })
    }

    @Test("ControlRequest.mutates matches the table for the page requests")
    func mutatesMatchesTheTable() {
        #expect(!ControlRequest.getPage(key: nil).mutates)
        #expect(!ControlRequest.renderPage(key: testPageKey, maxEdge: 64).mutates)
        #expect(ControlRequest.showPage(key: testPageKey).mutates)
    }

    @Test("a delete emits .sceneDeleted, then .pageChanged")
    func deleteEventOrder() async {
        let service = makeLocalService(store: RecordingStore(), canvas: RecordingCanvas(view: .page(testPageKey), frames: [testRef]))
        var events = service.events().makeAsyncIterator()
        _ = await service.run(.organize(.delete(testRef)))
        #expect(await events.next() == .sceneDeleted(testRef))
        #expect(await events.next() == .pageChanged(key: testPageKey, digest: testPageDigest))
    }

    @Test("a create emits .sceneCreated, then .pageChanged, and the canvas hears the page")
    func createEventOrder() async {
        let canvas = RecordingCanvas(view: .page(testPageKey), frames: [testRef])
        let service = makeLocalService(store: RecordingStore(), canvas: canvas)
        var events = service.events().makeAsyncIterator()
        let spec = CreateScene(library: "lib", category: "c", id: "second", name: "Second", from: .blank(width: 100, height: 100, kind: .still))
        guard case .created = await service.run(.createScene(spec)) else { Issue.record("expected created"); return }
        guard case .sceneCreated = await events.next() else { Issue.record("expected sceneCreated first"); return }
        #expect(await events.next() == .pageChanged(key: testPageKey, digest: RecordingStore.pageDigest(version: 1)))
        #expect(canvas.changedPages.withLock { $0 }.map(\.digest) == [RecordingStore.pageDigest(version: 1)])
    }

    @Test("two concurrent page changes reach the canvas in commit order")
    func concurrentPageChangesKeepOrder() async {
        let store = RecordingStore()
        let canvas = RecordingCanvas(view: .page(testPageKey), frames: [testRef])
        let service = makeLocalService(store: store, canvas: canvas)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    let spec = CreateScene(library: "lib", category: "c", id: "s\(index)", name: "S", from: .blank(width: 100, height: 100, kind: .still))
                    _ = await service.run(.createScene(spec))
                }
            }
        }
        let digests = canvas.changedPages.withLock { $0 }.map(\.digest)
        #expect(digests == (1...8).map { RecordingStore.pageDigest(version: $0) })
    }

    @Test("an edit that changes the canvas size calls pageChanged and emits .pageChanged after .sceneChanged; any other edit does not")
    func sizeChangingEditChangesThePage() async {
        let canvas = RecordingCanvas(view: .page(testPageKey), frames: [testRef])
        let service = makeLocalService(store: RecordingStore(), canvas: canvas)
        var events = service.events().makeAsyncIterator()
        _ = await service.run(retitleRequest(dryRun: false))
        #expect(canvas.changedPages.withLock { $0 }.isEmpty)
        let resize = SceneEdit(label: "Resize", expectedDigest: nil, ops: [.setCanvas(CanvasSettings(width: 200, height: 100))])
        guard case .edit = await service.run(.editScene(ref: testRef, edit: resize, dryRun: false)) else { Issue.record("expected edit"); return }
        guard case .sceneChanged = await events.next() else { Issue.record("expected sceneChanged"); return }
        guard case .sceneChanged = await events.next() else { Issue.record("expected sceneChanged"); return }
        #expect(await events.next() == .pageChanged(key: testPageKey, digest: RecordingStore.pageDigest(version: 1)))
        #expect(canvas.changedPages.withLock { $0 }.count == 1)
    }

    @Test("undo and revert of a resize call pageChanged once and emit .pageChanged after .sceneChanged")
    func undoOfAResizeChangesThePage() async {
        for request in [undoRequest(), undoRequest(revision: 1)] {
            let canvas = RecordingCanvas(view: .page(testPageKey), frames: [testRef])
            let store = RecordingStore(undoCanvas: CanvasSettings(width: 200, height: 100))
            let service = makeLocalService(store: store, canvas: canvas)
            var events = service.events().makeAsyncIterator()
            guard case .edit = await service.run(request) else { Issue.record("expected edit"); return }
            guard case .sceneChanged = await events.next() else { Issue.record("expected sceneChanged"); return }
            #expect(await events.next() == .pageChanged(key: testPageKey, digest: RecordingStore.pageDigest(version: 1)))
            #expect(canvas.changedPages.withLock { $0 }.count == 1)
        }
    }

    @Test("an undo that keeps the canvas size, and an edit that changes only fps, call no pageChanged")
    func sameSizeChangesLeaveThePage() async {
        let canvas = RecordingCanvas(view: .page(testPageKey), frames: [testRef])
        let service = makeLocalService(store: RecordingStore(), canvas: canvas)
        _ = await service.run(undoRequest())
        var settings = CanvasSettings(width: 100, height: 100)
        settings.fps = 60
        let fps = SceneEdit(label: "Frame rate", expectedDigest: nil, ops: [.setCanvas(settings)])
        guard case .edit = await service.run(.editScene(ref: testRef, edit: fps, dryRun: false)) else { Issue.record("expected edit"); return }
        #expect(canvas.changedPages.withLock { $0 }.isEmpty)
    }

    @Test("page.render answers .pageImage with the page digest, with the app open or closed")
    func renderPageAnswersAPageImage() async {
        for canvas in [RecordingCanvas(view: .page(testPageKey), frames: [testRef]), nil] {
            let service = makeLocalService(store: RecordingStore(), canvas: canvas)
            guard case .pageImage(_, _, _, let digest) = await service.run(.renderPage(key: testPageKey, maxEdge: 64)) else {
                Issue.record("expected pageImage")
                continue
            }
            #expect(digest == testPageDigest)
        }
    }

    @Test("page.render reads the page again after it loads the scenes, and answers the newer digest when the page changed")
    func renderPageRetriesWhenThePageChanged() async {
        let store = RecordingStore(pageChangesOnSceneRead: 1)
        let service = makeLocalService(store: store, canvas: nil)
        guard case .pageImage(_, _, _, let digest) = await service.run(.renderPage(key: testPageKey, maxEdge: 64)) else {
            Issue.record("expected pageImage")
            return
        }
        #expect(digest == RecordingStore.pageDigest(version: 1))
    }

    @Test("page.get with no key lists the pages without frames")
    func getPageListsPages() async {
        let library = LibrarySummary(id: "lib", name: "Lib", summary: "", symbol: "folder", order: 0, sceneCount: 1)
        let service = makeLocalService(store: RecordingStore(libraryList: [library]), canvas: nil)
        guard case .pages(let pages) = await service.run(.getPage(key: nil)) else { Issue.record("expected pages"); return }
        #expect(pages.count == 1)
        #expect(pages.first?.key == testPageKey)
        #expect(pages.first?.library == "lib")
        #expect(pages.first?.frameCount == 1)
        #expect(pages.first?.digest == testPageDigest)
    }

    @Test("page.show with no canvas is unavailable, and the fix says to open the app")
    func showPageWithoutTheApp() async {
        let service = makeLocalService(store: RecordingStore(), canvas: nil)
        guard case .failure(let failure) = await service.run(.showPage(key: testPageKey)) else { Issue.record("expected failure"); return }
        #expect(failure.code == .unavailable)
        #expect(!failure.fix.isEmpty)
    }

    @Test("status carries the view of the canvas, and openScene is the focused frame")
    func statusCarriesTheView() async {
        let page = RecordingCanvas(view: .page(testPageKey), frames: [testRef])
        guard case .status(let onPage) = await makeLocalService(store: RecordingStore(), canvas: page).run(.status) else { Issue.record("expected status"); return }
        #expect(onPage.view == .page(testPageKey))
        #expect(onPage.openScene == nil)

        let focused = RecordingCanvas(open: testRef)
        guard case .status(let onFrame) = await makeLocalService(store: RecordingStore(), canvas: focused).run(.status) else { Issue.record("expected status"); return }
        #expect(onFrame.view == .focused(page: testPageKey, sceneID: testRef.scene))
        #expect(onFrame.openScene == testRef)
    }

    @Test("an edit to a frame of the shown page that is not focused is live")
    func editOfAnUnfocusedFrameIsLive() async {
        let canvas = RecordingCanvas(view: .page(testPageKey), frames: [testRef])
        let service = makeLocalService(store: RecordingStore(), canvas: canvas)
        guard case .edit(let report) = await service.run(retitleRequest(dryRun: false)) else { Issue.record("expected edit"); return }
        #expect(report.persisted && report.live && report.undoable)
        #expect(canvas.applied.withLock { $0 } == ["Retitle"])
    }
}
