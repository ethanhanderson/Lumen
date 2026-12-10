import Foundation
import LumenComponents
import LumenEdit
import Synchronization
@testable import LumenControl
@testable import LumenStore

// Small conformers of the collaborators of the units under test. They record calls; they never stand in for
// `LocalSceneService`, `RemoteSceneService` or `ControlServer`.

let testRef = SceneRef(library: "lib", scene: "poster")

let testCatalog = ComponentCatalog(
    common: [PropSpec(name: "opacity", type: .number)],
    components: [
        ComponentSpec(name: "Group", props: []),
        ComponentSpec(name: "Text", props: [PropSpec(name: "text", type: .string, defaultValue: .string(""))])
    ]
)

func testDocument(title: String = "Hello") -> SceneDocument {
    SceneDocument(
        id: "poster",
        meta: SceneMeta(name: "Poster", kind: .still),
        canvas: CanvasSettings(width: 100, height: 100),
        root: SceneNode(type: "Group", id: "root", children: [
            SceneNode(type: "Text", id: "title", props: ["text": .string(title)])
        ])
    )
}

func testSummary(_ document: SceneDocument, revision: Int) -> SceneSummary {
    SceneSummary(
        ref: testRef, categoryID: "c", order: 0, name: "Poster", summary: "", kind: .still, tags: [],
        width: document.canvas.width, height: document.canvas.height, fps: 30, duration: 0, origin: .authored,
        digest: SceneDigest.of(document), revision: revision, updatedAt: Date(timeIntervalSince1970: 0),
        componentTypes: ["Group", "Text"], nodeCount: 2
    )
}

/// The key of the page that holds `testRef` in the fixtures (`lib` / category `c`, as `testSummary` says).
let testPageKey = "lib/c"

/// The page digest of the fixture store.
let testPageDigest = PageDigest(value: "00000000000000a1")

/// The page of the fixture store: `testRef` at the origin (the automatic grid).
func testPage(digest: PageDigest = testPageDigest) -> PageSnapshot {
    let document = testDocument()
    let rect = FrameRect(x: 0, y: 0, width: 100, height: 100)
    let frame = PageFrameInfo(ref: testRef, name: "Poster", kind: .still, rect: rect, sceneDigest: SceneDigest.of(document), origin: .authored)
    let category = CategorySummary(id: testPageKey, libraryID: "lib", categoryID: "c", name: "Posters", summary: "", symbol: "photo", media: .image, order: 0, sceneCount: 1)
    return PageSnapshot(category: category, frames: [frame], bounds: rect, digest: digest)
}

/// A shared log of the calls that a test wants to see in order.
final class CallTrace: Sendable {
    private let entries = Mutex<[String]>([])
    var log: [String] { entries.withLock { $0 } }
    func add(_ entry: String) { entries.withLock { $0.append(entry) } }
}

/// A store with one scene. It records each commit.
final class RecordingStore: SceneStoring {
    struct State {
        var document = testDocument()
        var revision = 1
        var commits: [String] = []
        /// The `expecting` digest of each `undo` and `revert`, in call order.
        var undos: [SceneDigest] = []
    }

    let state = Mutex(State())
    /// When set, `commit` throws it (a store-side conflict).
    let commitError: StoreError?
    /// When set, `undo` and `revert` throw it (a store that has no earlier revision).
    let undoError: StoreError?
    /// When set, `undo` and `revert` give the scene this canvas (a store that steps back over a resize); the page gets its next digest.
    let undoCanvas: CanvasSettings?
    /// The number of the first `scene(_:)` reads that change the page right after they return (an edit that lands while a page renders).
    let pageChangesOnSceneRead: Mutex<Int>
    /// The `limit` of each `scenes(matching:)` call and of each `revisions(of:limit:)` call, in call order.
    let limits = Mutex<[Int]>([])
    /// The libraries that `libraries()` lists (none by default).
    let libraryList: [LibrarySummary]
    /// Logs `"page"` for each `page` call, when set.
    let trace: CallTrace?
    let pageState = Mutex(testPage())
    /// The number of page changes so far (`create`, a size-changing `commit`); each one gives the page its next digest
    /// (`pageDigest(version:)`), so a test sees the order of the snapshots.
    private let pageVersion = Mutex(0)

    init(commitError: StoreError? = nil, undoError: StoreError? = nil, undoCanvas: CanvasSettings? = nil, pageChangesOnSceneRead: Int = 0, libraryList: [LibrarySummary] = [], trace: CallTrace? = nil) {
        self.undoCanvas = undoCanvas
        self.pageChangesOnSceneRead = Mutex(pageChangesOnSceneRead)
        self.commitError = commitError
        self.undoError = undoError
        self.libraryList = libraryList
        self.trace = trace
    }

    var commitCount: Int { state.withLock { $0.commits.count } }
    var undoDigests: [SceneDigest] { state.withLock { $0.undos } }
    var storedDocument: SceneDocument { state.withLock { $0.document } }

    func libraries() async throws -> [LibrarySummary] { libraryList }
    func categories(in library: String) async throws -> [CategorySummary] { [] }
    func scenes(matching query: SceneQuery) async throws -> (scenes: [SceneSummary], total: Int) {
        limits.withLock { $0.append(query.limit) }
        let summary = state.withLock { testSummary($0.document, revision: $0.revision) }
        return ([summary], 1)
    }
    func scene(_ ref: SceneRef) async throws -> StoredScene {
        let stored = state.withLock { StoredScene(summary: testSummary($0.document, revision: $0.revision), document: $0.document, assetDirectory: nil) }
        let changes = pageChangesOnSceneRead.withLock { remaining -> Bool in
            defer { remaining = max(remaining - 1, 0) }
            return remaining > 0
        }
        if changes { bumpPage() }
        return stored
    }
    func summary(_ ref: SceneRef) async throws -> SceneSummary {
        state.withLock { testSummary($0.document, revision: $0.revision) }
    }
    func revisions(of ref: SceneRef, limit: Int) async throws -> [RevisionSummary] {
        limits.withLock { $0.append(limit) }
        return []
    }
    func commit(_ outcome: EditOutcome, forward: [SceneOp], label: String, author: EditAuthor, to ref: SceneRef, expecting digest: SceneDigest) async throws -> SceneSummary {
        if let commitError { throw commitError }
        let summary = state.withLock { state -> SceneSummary in
            let resized = outcome.document.canvas != state.document.canvas
            state.document = outcome.document
            state.revision += 1
            state.commits.append(label)
            if resized { bumpPage() }
            return testSummary(state.document, revision: state.revision)
        }
        return summary
    }
    /// The next page state: a new digest, as the store gives when a frame is added or re-placed.
    private func bumpPage() {
        let version = pageVersion.withLock { value -> Int in value += 1; return value }
        pageState.withLock { $0.digest = Self.pageDigest(version: version) }
    }
    static func pageDigest(version: Int) -> PageDigest { PageDigest(value: String(format: "%016x", 0xb0 + version)) }
    func create(_ document: SceneDocument, in library: String, category: String, origin: SceneOrigin, author: EditAuthor) async throws -> SceneSummary {
        await Task.yield()
        bumpPage()
        return testSummary(document, revision: 1)
    }
    func delete(_ ref: SceneRef) async throws {}
    // A one-scene store holds no linked copy (I-APP-LINK-1): the link tests use a real `SceneDatabase`.
    func createLink(to source: SceneRef, id: String, name: String, in library: String, category: String, author: EditAuthor) async throws -> SceneSummary {
        throw StoreError.badLink("RecordingStore holds no linked copy.")
    }
    func unlink(_ ref: SceneRef) async throws -> SceneSummary { try await summary(ref) }
    func copies(of source: SceneRef) async throws -> [SceneSummary] { [] }
    func move(_ ref: SceneRef, toCategory category: String, index: Int?) async throws {}
    func undo(_ ref: SceneRef, author: EditAuthor, expecting: SceneDigest) async throws -> StoredEdit { try await storedEdit(expecting: expecting) }
    func revert(_ ref: SceneRef, toRevision revision: Int, author: EditAuthor, expecting: SceneDigest) async throws -> StoredEdit { try await storedEdit(expecting: expecting) }
    /// The stored scene as a no-change `StoredEdit`. It records `expecting`.
    private func storedEdit(expecting: SceneDigest) async throws -> StoredEdit {
        if let undoError { throw undoError }
        if let undoCanvas {
            state.withLock { $0.document.canvas = undoCanvas }
            bumpPage()
        }
        let stored = try await scene(testRef)
        state.withLock { $0.undos.append(expecting) }
        let outcome = EditOutcome(document: stored.document, digest: stored.summary.digest, inverse: [], changedNodes: [], impact: .structure)
        return StoredEdit(scene: stored, outcome: outcome)
    }
    func importLibrary(from folder: URL, author: EditAuthor, generatedScenes: [String: String]) async throws -> ImportReport {
        ImportReport(library: "lib", created: 0, updated: 0, unchanged: 0, issues: [], conflicts: [])
    }
    func exportLibrary(_ id: String, to folder: URL, canonical: Bool) async throws -> [String] { [] }
    func drift(of library: String, against folder: URL) async throws -> [LibraryDrift] { [] }
    func page(_ key: String) async throws -> PageSnapshot {
        trace?.add("page")
        return pageState.withLock { $0 }
    }
    func pages(in library: String) async throws -> [PageSnapshot] { [pageState.withLock { $0 }] }
    func folders() async throws -> [FolderSummary] { [] }
    func upsertFolder(_ manifest: FolderManifest) async throws {}
    func deleteFolder(_ id: String) async throws {}
    func createLibrary(_ manifest: LibraryManifest, folder: String?, at directory: URL) async throws -> LibrarySummary {
        LibrarySummary(id: manifest.id, name: manifest.name, summary: "", symbol: "", order: 0, sceneCount: 0, folderID: folder)
    }
    func setFolder(ofLibrary id: String, to folder: String?) async throws {}
    func movePage(_ key: String, toLibrary target: String, index: Int?) async throws -> [SceneMove] { [] }
    func deletePage(_ key: String) async throws -> [SceneRef] { [] }
    func deleteLibrary(_ id: String) async throws {}
    func importFolder(from directory: URL) async throws -> [String] { [] }
    func exportFolder(_ id: String, to directory: URL) async throws -> [String] { [] }
}

/// A canvas that shows `view` and records each applied label. The frames of the shown page are `frames`: `apply` returns
/// true for one of them (focused or not), and false for any other scene.
final class RecordingCanvas: LiveCanvas {
    private let current: Mutex<CanvasView?>
    let frames: Set<SceneRef>
    /// The focused frame (`view` is `.focused`), or nil.
    var open: SceneRef? { current.withLock { $0?.focusedRef } }
    var shownView: CanvasView? { current.withLock { $0 } }
    let applied = Mutex<[String]>([])
    /// The `base` digest of each `apply`, in call order.
    let bases = Mutex<[SceneDigest]>([])

    /// Every `closed` call, in order.
    let closedRefs = Mutex<[SceneRef]>([])
    /// Every `pageChanged` page, in order.
    let changedPages = Mutex<[PageSnapshot]>([])
    /// The number of `librariesChanged` calls.
    let librariesChangedCount = Mutex(0)
    /// Logs `"canvas"` for each `pageChanged`, when set.
    let trace: CallTrace?

    /// A canvas with `open` focused; `open` is the only frame of its page.
    init(open: SceneRef?, trace: CallTrace? = nil) {
        current = Mutex(open.map { CanvasView.focused(page: "\($0.library)/c", sceneID: $0.scene) })
        frames = open.map { [$0] } ?? []
        self.trace = trace
    }

    /// A canvas that shows `view`, whose page holds `frames`.
    init(view: CanvasView?, frames: Set<SceneRef>, trace: CallTrace? = nil) {
        current = Mutex(view)
        self.frames = frames
        self.trace = trace
    }

    func view() async -> CanvasView? { shownView }
    func show(page key: String) async throws { current.withLock { $0 = .page(key) } }
    func focus(_ ref: SceneRef) async throws { current.withLock { $0 = .focused(page: "\(ref.library)/c", sceneID: ref.scene) } }
    func closed(_ ref: SceneRef) async {
        closedRefs.withLock { $0.append(ref) }
        current.withLock { if $0?.focusedRef == ref { $0 = .page($0?.page ?? "") } }
    }
    func pageChanged(_ page: PageSnapshot) async {
        trace?.add("canvas")
        changedPages.withLock { $0.append(page) }
    }
    func librariesChanged() async {
        trace?.add("libraries")
        librariesChangedCount.withLock { $0 += 1 }
    }
    func apply(_ outcome: EditOutcome, base: SceneDigest, to ref: SceneRef, label: String) async -> Bool {
        guard shownView != nil, frames.contains(ref) else { return false }
        applied.withLock { $0.append(label) }
        bases.withLock { $0.append(base) }
        return true
    }
    func capture(_ ref: SceneRef, time: Double?, maxEdge: Int) async throws -> Data { Data([0x89]) }
}

struct StubRenderer: SceneRendering {
    func png(of scene: StoredScene, time: Double?, maxEdge: Int) async throws -> Data { Data([0x89]) }
    func png(ofPage page: PageSnapshot, scenes: [StoredScene], maxEdge: Int) async throws -> Data { Data([0x89]) }
}

/// The service behind a server in the round-trip tests: answers `status`, and pushes events on demand.
final class FixedService: SceneService {
    let continuations = Mutex<[AsyncStream<ControlEvent>.Continuation]>([])

    func run(_ request: ControlRequest) async -> ControlResponse {
        .status(StatusReport(appRunning: true, openScene: nil, storePath: "/x", sceneCount: 1, catalogVersion: 1, protocolVersion: ControlProtocol.version))
    }

    func events() -> AsyncStream<ControlEvent> {
        let (stream, continuation) = AsyncStream<ControlEvent>.makeStream()
        continuations.withLock { $0.append(continuation) }
        return stream
    }

    func push(_ event: ControlEvent) {
        continuations.withLock { list in list.forEach { $0.yield(event) } }
    }
}

func makeLocalService(store: RecordingStore, canvas: RecordingCanvas?) -> LocalSceneService {
    LocalSceneService(store: store, catalog: testCatalog, canvas: canvas, renderer: StubRenderer(), author: .agent)
}

/// An edit that retitles the Text node, against the stored document's digest unless `digest` is given.
func retitleRequest(digest: SceneDigest? = nil, dryRun: Bool) -> ControlRequest {
    let edit = SceneEdit(
        label: "Retitle",
        expectedDigest: digest ?? SceneDigest.of(testDocument()),
        ops: [.setProps(node: "title", props: ["text": .string("Bye")])]
    )
    return .editScene(ref: testRef, edit: edit, dryRun: dryRun)
}

/// An undo request with the digest of the stored document.
func undoRequest(digest: SceneDigest? = nil, revision: Int? = nil) -> ControlRequest {
    .undo(ref: testRef, expectedDigest: digest ?? SceneDigest.of(testDocument()), revision: revision)
}

/// A socket path that is private to one test. No store lock applies to it (`ControlServer.run` Requires the lock for
/// the app's own socket).
func shortSocketURL() -> URL {
    URL(fileURLWithPath: "/tmp/lumen-\(UUID().uuidString.prefix(8)).sock")
}
