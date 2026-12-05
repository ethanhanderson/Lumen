import Foundation
import LumenComponents
import LumenEdit
import LumenStore
import Synchronization

/// The one entry point of the control surface. The CLI, the MCP server and the socket server all call it.
public protocol SceneService: Sendable {
    /// Runs one request.
    /// - Ensures: never throws and never traps on bad input; every failure is `.failure(ControlFailure)`.
    func run(_ request: ControlRequest) async -> ControlResponse
    /// The change events of this service. Each call returns a new stream.
    /// - Ensures: a stream buffers the newest 256 events; a subscriber that falls behind loses the OLDEST events.
    func events() -> AsyncStream<ControlEvent>
}

/// Runs requests against a store in this process, and shows edits on the live canvas when there is one.
///
/// ONE EDIT PATH. The agent tools, the CLI, and the app's own edits (the inspector, the timeline, the Edit-menu undo)
/// all go through `run(.editScene)` or `run(.undo)` with the digest that the caller holds. No caller writes to the store
/// or to the canvas by another route.
///
/// - I-APP-EDIT-4: the store commit comes before the canvas; the canvas never holds a change that the store does not.
///   So `canvas.apply` runs only after `store.commit` (or `store.undo`/`store.revert`) returned, and a failed commit
///   leaves the canvas unchanged.
public final class LocalSceneService: SceneService {
    let store: any SceneStoring
    let catalog: ComponentCatalog
    let canvas: (any LiveCanvas)?
    let renderer: any SceneRendering
    let author: EditAuthor
    let storePath: String
    let gate: EditGate
    let subscribers = Mutex<[Int: AsyncStream<ControlEvent>.Continuation]>([:])
    let nextSubscriber = Mutex<Int>(0)

    public init(store: any SceneStoring, catalog: ComponentCatalog, canvas: (any LiveCanvas)?, renderer: any SceneRendering, author: EditAuthor, storePath: String = "", gate: EditGate = EditGate()) {
        self.store = store
        self.catalog = catalog
        self.canvas = canvas
        self.renderer = renderer
        self.author = author
        self.storePath = storePath
        self.gate = gate
    }

    /// Runs `request`.
    ///
    /// `.editScene` contract (I-APP-CTL-1, I-APP-CTL-2, I-APP-EDIT-4):
    /// 1. Load the scene; `SceneEditor.apply(edit, to: document, catalog:)`.
    /// 2. On `dryRun`: store nothing, call no canvas; return `EditReport(persisted: false, live: false, undoable: false, dryRun: true)`.
    /// 3. Otherwise `store.commit(...)` FIRST, then `canvas.apply(outcome, base: <digest before the commit>, to: ref, label: edit.label)`.
    ///    `persisted` is true only after the commit returned. `live` and `undoable` are the result of `canvas.apply`
    ///    (false with no canvas).
    /// 4. A failure changes nothing, in the store and on the canvas.
    ///
    /// `.undo(ref, expectedDigest, revision)`: `store.undo(ref, author:, expecting: expectedDigest)` when `revision` is nil,
    /// else `store.revert(ref, toRevision: revision, author:, expecting: expectedDigest)`. Then
    /// `canvas.apply(stored.outcome, base: expectedDigest, to: ref, label:)`. The label is `Undo <label of the newest revision
    /// before the call>`, or `Revert to <revision>` for a revert. The app's Edit-menu undo calls this with the digest of its
    /// canvas document.
    /// Returns `.edit(EditReport)`: `applied` is the `opCount` of the new revision (0 when it has no operation list),
    /// `revision` is `stored.scene.summary.revision`, `persisted` is true, `live`/`undoable` come from `canvas.apply`.
    ///
    /// `EditReport.warnings`: holds `"generated scene: a generator will overwrite this edit"` when the scene origin is
    /// `.generated(by:)`, for an edit, a dry run and an undo.
    ///
    /// `.render`: use `canvas.capture` when `ref` is the open scene, else `renderer.png`.
    ///
    /// Failure mapping. Every failure is `.failure(ControlFailure)`; `message` says what failed and `fix` says what to do next.
    ///
    /// | Error | `ControlFailure.Code` | Also set |
    /// |---|---|---|
    /// | `StoreError.notFound`, `.unknownLibrary`, `.unknownCategory`, `.unknownRevision` | `.notFound` | `fix` names the tool that lists valid values (`scene.find`, `scene.history`) |
    /// | `StoreError.duplicate` | `.invalid` | `fix`: use another id |
    /// | `StoreError.conflict(expected:actual:)` | `.conflict` | `actualDigest`; `fix`: read the scene again with `scene.get` |
    /// | `StoreError.invalid(issues)` | `.invalid` | `issues` |
    /// | `StoreError.locked`, `.readOnly` | `.locked` | `fix`: open Lumen or stop the other process |
    /// | `StoreError.closed` | `.unavailable` | `fix`: run the command again |
    /// | `StoreError.badQuery` | `.badRequest` | `fix` names the field and its range |
    /// | `StoreError.io` | `.internalError` | |
    /// | `EditError.conflict(expected:actual:)` | `.conflict` | `actualDigest`; `fix` as above |
    /// | `EditError.tooManyOps` | `.badRequest` | `fix`: split the batch |
    /// | `EditError.operation(index:issue:)` | `.invalid` | `issues == [issue]`; `message` names `index` |
    /// | `EditError.invalid(issues)` | `.invalid` | `issues` |
    /// | a `ControlFailure` thrown by the canvas or the renderer | the same failure, unchanged | |
    /// | any other error | `.internalError` | |
    public func run(_ request: ControlRequest) async -> ControlResponse {
        await run(request, author: author)
    }

    /// Runs `request` and records `author` on each revision and event that it causes (the default author of `init` is not used).
    public func run(_ request: ControlRequest, author: EditAuthor) async -> ControlResponse {
        do {
            return try await handle(request, author: author)
        } catch {
            return .failure(ControlFailure.describing(error))
        }
    }

    /// - Ensures: each stream buffers 256 events. A subscriber that reads more slowly than the service emits loses the OLDEST events
    ///   (the stream keeps the newest 256); it never blocks the service.
    /// - Ensures: each event that this service causes (`sceneChanged`, `sceneCreated`, `sceneDeleted`,
    ///   `sceneOpened`) reaches every stream that is open.
    public func events() -> AsyncStream<ControlEvent> {
        let (stream, continuation) = AsyncStream<ControlEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        let id = nextSubscriber.withLock { next -> Int in
            next += 1
            return next
        }
        subscribers.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.subscribers.withLock { $0.removeValue(forKey: id) }
        }
        return stream
    }
}
