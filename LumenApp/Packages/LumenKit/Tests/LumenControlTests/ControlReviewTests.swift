import Foundation
import LumenComponents
import LumenEdit
import Synchronization
import Testing
@testable import LumenControl
@testable import LumenStore

/// A canvas that records `base` and the new digest of each `apply`, and lets other tasks run inside `apply`.
final class OrderingCanvas: LiveCanvas {
    struct Step: Equatable {
        var base: SceneDigest
        var digest: SceneDigest
    }

    let steps = Mutex<[Step]>([])

    func view() async -> CanvasView? { .focused(page: testPageKey, sceneID: testRef.scene) }
    func show(page key: String) async throws {}
    func focus(_ ref: SceneRef) async throws {}
    func pageChanged(_ page: PageSnapshot) async {}
    func closed(_ ref: SceneRef) async {}
    func librariesChanged() async {}
    func apply(_ outcome: EditOutcome, base: SceneDigest, to ref: SceneRef, label: String) async -> Bool {
        steps.withLock { $0.append(Step(base: base, digest: outcome.digest)) }
        await Task.yield()
        return true
    }
    func capture(_ ref: SceneRef, time: Double?, maxEdge: Int) async throws -> Data { Data([0x89]) }
}

/// A renderer that records the `maxEdge` of each call.
final class EdgeRenderer: SceneRendering {
    let edges = Mutex<[Int]>([])
    func png(of scene: StoredScene, time: Double?, maxEdge: Int) async throws -> Data {
        edges.withLock { $0.append(maxEdge) }
        return Data([0x89])
    }
    func png(ofPage page: PageSnapshot, scenes: [StoredScene], maxEdge: Int) async throws -> Data { Data([0x89]) }
}

private struct Boom: LocalizedError {
    var errorDescription: String? { "secret /Users/someone/path" }
}

private func edit(_ text: String, label: String = "Retitle") -> ControlRequest {
    .editScene(ref: testRef, edit: SceneEdit(label: label, expectedDigest: nil, ops: [.setProps(node: "title", props: ["text": .string(text)])]), dryRun: false)
}

@Suite("LocalSceneService: order, author, errors")
struct LocalServiceReviewTests {
    @Test("fix 1: 20 concurrent edits of one scene reach the canvas and the events in commit order")
    func concurrentEditsKeepOrder() async throws {
        let store = RecordingStore()
        let canvas = OrderingCanvas()
        let service = LocalSceneService(store: store, catalog: testCatalog, canvas: canvas, renderer: StubRenderer(), author: .agent)
        var events = service.events().makeAsyncIterator()
        let reports = await withTaskGroup(of: EditReport?.self) { group in
            for index in 0..<20 {
                group.addTask {
                    guard case .edit(let report) = await service.run(edit("v\(index)")) else { return nil }
                    return report
                }
            }
            var all: [EditReport] = []
            for await report in group { if let report { all.append(report) } }
            return all
        }
        #expect(reports.count == 20)
        #expect(Set(reports.map(\.revision)) == Set(2...21))
        let steps = canvas.steps.withLock { $0 }
        #expect(steps.count == 20)
        #expect(steps.first?.base == SceneDigest.of(testDocument()))
        for index in steps.indices.dropFirst() {
            #expect(steps[index].base == steps[index - 1].digest, "step \(index) did not start from the digest of the step before")
        }
        var seen: [SceneDigest] = []
        for _ in 0..<20 {
            guard case .sceneChanged(_, let digest, _, _)? = await events.next() else { Issue.record("missing event"); return }
            seen.append(digest)
        }
        #expect(seen == steps.map(\.digest))
    }

    @Test("fix 1: edits of different scenes do not wait for each other")
    func gateKeysByScene() async {
        let gate = EditGate()
        let other = SceneRef(library: "lib", scene: "other")
        let (started, signal) = AsyncStream<Void>.makeStream()
        let blocker = Task { await gate.run(testRef) { for await _ in started { return } } }
        let finished = await gate.run(other) { true }
        signal.yield()
        await blocker.value
        #expect(finished)
    }

    @Test("fix 2: each request carries its own author")
    func authorPerRequest() async throws {
        let service = makeLocalService(store: RecordingStore(), canvas: nil)
        var events = service.events().makeAsyncIterator()
        _ = await service.run(edit("a"), author: .user)
        _ = await service.run(edit("b"), author: .generator)
        _ = await service.run(edit("c"))
        var authors: [EditAuthor] = []
        for _ in 0..<3 {
            guard case .sceneChanged(_, _, _, let author)? = await events.next() else { Issue.record("missing event"); return }
            authors.append(author)
        }
        #expect(authors == [.user, .generator, .agent])
    }

    @Test("fix 6: scene.get with an unknown `under` is notFound and the fix names the call without `under`")
    func unknownUnder() async {
        let service = makeLocalService(store: RecordingStore(), canvas: nil)
        let response = await service.run(.getScene(ref: testRef, detail: .concise, under: "nope", depth: nil, limit: 200))
        guard case .failure(let failure) = response else { Issue.record("expected failure, got \(response)"); return }
        #expect(failure.code == .notFound)
        #expect(failure.fix.contains("without `under`"))
    }

    @Test("fix 7: undo at revision 1 is invalid with `Nothing to undo`; an unknown explicit revision stays notFound")
    func nothingToUndo() async {
        let first = makeLocalService(store: RecordingStore(undoError: .unknownRevision(testRef, 1)), canvas: nil)
        guard case .failure(let nothing) = await first.run(undoRequest()) else { Issue.record("expected failure"); return }
        #expect(nothing.code == .invalid)
        #expect(nothing.message == "Nothing to undo")
        #expect(!nothing.fix.isEmpty)
        let second = makeLocalService(store: RecordingStore(undoError: .unknownRevision(testRef, 5)), canvas: nil)
        guard case .failure(let missing) = await second.run(undoRequest(revision: 5)) else { Issue.record("expected failure"); return }
        #expect(missing.code == .notFound)
    }

    @Test("fix 8: a subscriber that falls behind keeps the newest 256 events")
    func eventBufferKeepsTheNewest() async {
        let service = makeLocalService(store: RecordingStore(), canvas: nil)
        var events = service.events().makeAsyncIterator()
        for index in 0..<300 {
            service.emit(.sceneChanged(ref: testRef, digest: SceneDigest.of(testDocument()), revision: index, author: .agent))
        }
        var revisions: [Int] = []
        for _ in 0..<256 {
            guard case .sceneChanged(_, _, let revision, _)? = await events.next() else { Issue.record("missing event"); return }
            revisions.append(revision)
        }
        #expect(revisions.first == 44)
        #expect(revisions.last == 299)
    }

    @Test("fix 9: deleting the open scene tells the canvas, and status no longer names the scene")
    func deleteClosesTheCanvas() async {
        let canvas = RecordingCanvas(open: testRef)
        let service = makeLocalService(store: RecordingStore(), canvas: canvas)
        guard case .organized = await service.run(.organize(.delete(testRef))) else { Issue.record("expected organized"); return }
        #expect(canvas.closedRefs.withLock { $0 } == [testRef])
        guard case .status(let report) = await service.run(.status) else { Issue.record("expected status"); return }
        #expect(report.openScene == nil)
    }

    @Test("fix 10: scene.nodes removes duplicate ids and refuses more than 50")
    func nodeIDCap() async {
        let service = makeLocalService(store: RecordingStore(), canvas: nil)
        guard case .nodes(let found, _, let missing) = await service.run(.getNodes(ref: testRef, ids: ["title", "title", "none", "none"])) else { Issue.record("expected nodes"); return }
        #expect(found.count == 1)
        #expect(missing == ["none"])
        let many = (0..<51).map { "n\($0)" }
        guard case .failure(let failure) = await service.run(.getNodes(ref: testRef, ids: many)) else { Issue.record("expected failure"); return }
        #expect(failure.code == .badRequest)
        #expect(failure.fix.contains("Split"))
        let fifty = Array(many.prefix(50)) + Array(many.prefix(50))
        guard case .nodes = await service.run(.getNodes(ref: testRef, ids: fifty)) else { Issue.record("50 distinct ids must pass"); return }
    }

    @Test("fix 12: a blank label, a negative time and a relative library path are badRequest in the handler")
    func handlersCheckTypedRequests() async {
        let service = makeLocalService(store: RecordingStore(), canvas: nil)
        let requests: [ControlRequest] = [
            edit("x", label: " \n"),
            .render(ref: testRef, time: -1, maxEdge: 512),
            .library(.drift(id: "lib", path: "relative/folder"))
        ]
        for request in requests {
            guard case .failure(let failure) = await service.run(request) else { Issue.record("expected failure for \(request)"); continue }
            #expect(failure.code == .badRequest)
        }
    }

    @Test("fix 12: maxEdge, history limit and find limit are clamped in the handler")
    func handlersClamp() async {
        let store = RecordingStore()
        let renderer = EdgeRenderer()
        let service = LocalSceneService(store: store, catalog: testCatalog, canvas: nil, renderer: renderer, author: .agent)
        _ = await service.run(.render(ref: testRef, time: nil, maxEdge: 100_000))
        _ = await service.run(.render(ref: testRef, time: nil, maxEdge: 1))
        #expect(renderer.edges.withLock { $0 } == [4096, 16])
        _ = await service.run(.history(ref: testRef, limit: 99_999))
        #expect(store.limits.withLock { $0.last } == 1000)
        _ = await service.run(.history(ref: testRef, limit: 0))
        #expect(store.limits.withLock { $0.last } == 1)
        _ = await service.run(.findScenes(SceneQuery(limit: 9000)))
        #expect(store.limits.withLock { $0.last } == 500)
    }

    @Test("fix 12: components.describe with types [] gives every component")
    func emptyTypesMeansAll() async {
        let service = makeLocalService(store: RecordingStore(), canvas: nil)
        guard case .components(let all) = await service.run(.describeComponents(types: [])) else { Issue.record("expected components"); return }
        #expect(all.components.count == testCatalog.components.count)
    }

    @Test("fix 12: an unknown error names its type only; a cancellation is unavailable `cancelled`")
    func failureMapping() {
        let unknown = ControlFailure.describing(Boom())
        #expect(unknown.code == .internalError)
        #expect(unknown.message.contains("Boom"))
        #expect(!unknown.message.contains("secret"))
        let cancelled = ControlFailure.describing(CancellationError())
        #expect(cancelled.code == .unavailable)
        #expect(cancelled.message == "cancelled")
    }
}

@Suite("Decoders and the command table: review fixes")
struct DecoderReviewTests {
    @Test("fix 4: library paths are absolute when they leave the client")
    func libraryPathsAreAbsolute() throws {
        guard case .library(.importFolder(let home, _)) = try Decoders.libraryImport(.object(["path": .string("~/lib")])) else { Issue.record("expected import"); return }
        #expect(home == NSHomeDirectory() + "/lib")
        guard case .library(.export(_, let relative, _)) = try Decoders.libraryExport(.object(["id": .string("l"), "path": .string("out/dir")])) else { Issue.record("expected export"); return }
        #expect(relative.hasPrefix("/") && relative.hasSuffix("/out/dir"))
        guard case .library(.drift(_, let status)) = try Decoders.libraryStatus(.object(["id": .string("l"), "path": .string("x")])) else { Issue.record("expected drift"); return }
        #expect(status.hasPrefix("/"))
    }

    @Test("fix 10: scene.nodes dedupes and caps in the decoder; detailed scene.get defaults to 200 nodes")
    func nodeAndOutlineDefaults() throws {
        guard case .getNodes(_, let ids) = try Decoders.sceneNodes(.object(["ref": .string("lib/poster"), "ids": .string("a,a,b")])) else { Issue.record("expected nodes"); return }
        #expect(ids == ["a", "b"])
        let many = JSONValue.array((0..<51).map { .string("n\($0)") })
        #expect(throws: ControlFailure.self) { try Decoders.sceneNodes(.object(["ref": .string("lib/poster"), "ids": many])) }
        guard case .getScene(_, _, _, _, let limit) = try Decoders.sceneGet(.object(["ref": .string("lib/poster"), "detail": .string("detailed")])) else { Issue.record("expected getScene"); return }
        #expect(limit == 200)
    }

    @Test("fix 12: scene.create accepts ops [], describe types [] is all, a blank label is badRequest")
    func smallDecoderFixes() throws {
        let create = JSONValue.object([
            "library": .string("l"), "category": .string("c"), "id": .string("new"), "name": .string("New"),
            "from": .object(["blank": .object(["width": .number(10), "height": .number(10), "kind": .string("still")])]),
            "ops": .array([])
        ])
        guard case .createScene(let spec) = try Decoders.sceneCreate(create) else { Issue.record("expected create"); return }
        #expect(spec.ops == [])
        guard case .describeComponents(let types) = try Decoders.componentsDescribe(.object(["types": .array([])])) else { Issue.record("expected describe"); return }
        #expect(types == nil)
        let blank = JSONValue.object([
            "ref": .string("lib/poster"), "label": .string("  "), "expectedDigest": .string("0000000000000000"),
            "ops": .array([.object(["op": .string("removeNode"), "node": .string("title")])])
        ])
        #expect(throws: ControlFailure.self) { try Decoders.sceneEdit(blank) }
    }

    @Test("fix 11: `mutates` agrees with `readOnly` of every command")
    func mutatesMatchesReadOnly() throws {
        let digest = JSONValue.string("0000000000000000")
        let ref = JSONValue.string("lib/poster")
        let samples: [String: JSONValue] = [
            "status": .object([:]),
            "scene.find": .object([:]),
            "scene.get": .object(["ref": ref]),
            "scene.nodes": .object(["ref": ref, "ids": .string("a")]),
            "components.describe": .object([:]),
            "scene.edit": .object(["ref": ref, "label": .string("L"), "expectedDigest": digest, "ops": .array([.object(["op": .string("removeNode"), "node": .string("a")])])]),
            "scene.create": .object(["library": .string("l"), "category": .string("c"), "id": .string("n"), "name": .string("N"), "from": .object(["duplicate": ref])]),
            "scene.open": .object(["ref": ref]),
            "scene.render": .object(["ref": ref]),
            "scene.history": .object(["ref": ref]),
            "scene.undo": .object(["ref": ref, "expectedDigest": digest]),
            "scene.organize": .object(["action": .string("delete"), "ref": ref]),
            "library.import": .object(["path": .string("/tmp/x")]),
            "library.export": .object(["id": .string("l"), "path": .string("/tmp/x")]),
            "library.status": .object([:]),
            "folder.set": .object(["id": .string("f"), "name": .string("F")]),
            "folder.delete": .object(["id": .string("f")]),
            "folder.export": .object(["id": .string("f"), "path": .string("/tmp/x")]),
            "library.create": .object(["id": .string("l"), "name": .string("L"), "path": .string("/tmp/x/l")]),
            "library.organize": .object(["action": .string("deletePage"), "page": .string("l/c")])
        ]
        // The page decoders are stubs until the build step; `PageCommandTests.mutatesMatchesTheTable` covers the page requests.
        for command in CommandTable.all where !command.name.hasPrefix("page.") {
            let input = try #require(samples[command.name], "no sample for \(command.name)")
            let request = try command.decode(input)
            #expect(request.mutates == !command.readOnly, "\(command.name): mutates and readOnly disagree")
        }
        #expect(!ControlRequest.editScene(ref: testRef, edit: SceneEdit(label: "L", expectedDigest: nil, ops: []), dryRun: true).mutates)
        #expect(!ControlRequest.library(.export(id: "l", path: "/x", canonical: true)).mutates)
    }

    @Test("fix 11: render and library wait 600 seconds, the rest 30; a read that is lost says no change was made")
    func timeoutsAndAdvice() {
        #expect(RemoteSceneService.timeoutSeconds(for: .status) == 30)
        #expect(RemoteSceneService.timeoutSeconds(for: retitleRequest(dryRun: false)) == 30)
        #expect(RemoteSceneService.timeoutSeconds(for: .render(ref: testRef, time: nil, maxEdge: 512)) == 600)
        #expect(RemoteSceneService.timeoutSeconds(for: .library(.status)) == 600)
        let lost = ControlResponse.failure(ControlFailure(code: .unavailable, message: RemoteSceneService.lostMessage, fix: ""))
        guard case .failure(let read) = RemoteSceneService.withAdvice(lost, for: .getNodes(ref: testRef, ids: [])) else { return }
        #expect(read.fix.contains("No change was made; try again"))
        guard case .failure(let write) = RemoteSceneService.withAdvice(lost, for: retitleRequest(dryRun: false)) else { return }
        #expect(write.fix.contains("UNKNOWN"))
        guard case .failure(let dry) = RemoteSceneService.withAdvice(lost, for: retitleRequest(dryRun: true)) else { return }
        #expect(dry.fix.contains("No change was made"))
    }

    @Test("fix 10 and 12: the schemas state the ranges")
    func schemasStateRanges() throws {
        func property(_ command: String, _ key: String) throws -> [String: JSONValue] {
            let table = try #require(CommandTable.command(named: command))
            guard case .object(let schema) = table.inputSchema, case .object(let properties)? = schema["properties"], case .object(let one)? = properties[key] else {
                throw ControlFailure(code: .internalError, message: "no property \(key)", fix: "")
            }
            return one
        }
        #expect(try property("scene.nodes", "ids")["maxItems"] == .number(50))
        #expect(try property("scene.get", "depth")["minimum"] == .number(0))
        #expect(try property("scene.get", "limit")["maximum"] == .number(2000))
        #expect(try property("scene.find", "limit")["maximum"] == .number(500))
        #expect(try property("scene.history", "limit")["maximum"] == .number(1000))
        #expect(try property("scene.render", "maxEdge")["minimum"] == .number(16))
        #expect(try property("scene.render", "time")["minimum"] == .number(0))
        let summary = try #require(CommandTable.command(named: "scene.get")).summary
        #expect(summary.contains("default 200"))
    }
}

@Suite("ControlServer ownership and permissions", .serialized)
struct SocketOwnershipTests {
    private func start(_ socket: URL) async throws -> (RemoteSceneService, Task<Void, Error>) {
        let task = Task { try await ControlServer(service: FixedService(), socket: socket).run() }
        for _ in 0..<60 {
            if let client = try? await RemoteSceneService.connect(socket: socket) { return (client, task) }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        throw ControlFailure(code: .unavailable, message: "no server", fix: "")
    }

    @Test("fix 3: a second server on a live socket fails, and the first keeps serving")
    func secondServerFails() async throws {
        let socket = shortSocketURL()
        let (client, first) = try await start(socket)
        defer { first.cancel() }
        do {
            try await ControlServer(service: FixedService(), socket: socket).run()
            Issue.record("the second server must not run")
        } catch let failure as ControlFailure {
            #expect(failure.code == .unavailable)
            #expect(failure.message.contains("another Lumen serves this socket"))
        }
        guard case .status = await client.run(.status) else { Issue.record("the first server stopped serving"); return }
        let again = try await RemoteSceneService.connect(socket: socket)
        guard case .status = await again.run(.status) else { Issue.record("a new client got no answer"); return }
    }

    @Test("fix 5: the socket file has mode 0600, and the server removes its file when it stops")
    func modeAndCleanup() async throws {
        let socket = shortSocketURL()
        let (_, task) = try await start(socket)
        var mode: mode_t = 0
        for _ in 0..<40 {
            var info = stat()
            if lstat(socket.path, &info) == 0 { mode = info.st_mode & 0o777 }
            if mode == 0o600 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(mode == 0o600)
        task.cancel()
        _ = await task.result
        var info = stat()
        #expect(lstat(socket.path, &info) != 0)
    }

    @Test("fix 5: a folder that the server creates has mode 0700")
    func createdFolderIsPrivate() throws {
        let folder = URL(fileURLWithPath: "/tmp/lumen-dir-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        try ControlSocket.prepareDirectory(of: folder.appendingPathComponent("s.sock"))
        var info = stat()
        #expect(lstat(folder.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
    }
}
