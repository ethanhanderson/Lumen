import Foundation
import LumenComponents
import LumenControl
import LumenEdit
import LumenStore

/// The oracle of every flow: it reads what is true in the test copy through its control socket, with the same
/// `RemoteSceneService` that the `lumen` CLI uses. The UI drives the app; the oracle checks the result. A flow does not
/// judge a result from the accessibility tree alone.
///
/// The client is linked into the test bundle (not a `lumen` binary), so it always matches the app of the same build.
/// Like the `lumen` CLI (`ServiceConnector`), it opens one connection for each request, and one for each wait for an event:
/// no connection outlives the call that needs it.
struct StoreOracle {
    /// The control socket of the test copy.
    let socket: URL

    /// The socket of a test store, by the same rule as the app (`StoreLocation.resolve`).
    static func socketURL(of store: URL) -> URL {
        StoreLocation.resolve(environment: ["LUMEN_STORE": store.path], bundleIdentifier: TestCopy.bundleIdentifier).socketURL
    }

    /// Connects to the control socket of the test copy.
    /// - Requires: the test copy runs with the store folder `store` (`XCUIApplication.testStore`).
    /// - Ensures: the service answers `.status` with `appRunning == true` and `storePath` in `store`.
    /// - Throws: `OracleError.noSocket` when no socket answers within `timeout`.
    static func connect(store: URL, timeout: Duration = .seconds(10)) async throws -> StoreOracle {
        let socket = socketURL(of: store)
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            // The socket file comes after the store opens; a launch on a fresh store first imports the libraries.
            let oracle = StoreOracle(socket: socket)
            if let status = try? await oracle.status(), status.appRunning, status.storePath.hasPrefix(store.path) {
                return oracle
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw OracleError.noSocket(path: socket.path)
    }

    /// The status of the app: what the canvas shows, and the store.
    /// - Throws: `OracleError.failure` for a `.failure` answer, `OracleError.unexpected` for any other answer.
    func status() async throws -> StatusReport {
        let response = try await answer(.status)
        guard case .status(let report) = response else { throw OracleError.unexpected(response) }
        return report
    }

    /// Waits until the canvas shows `view`. It reads `status()` every 100 ms: no `ControlEvent` reports a page choice or a
    /// Back, so it cannot wait for an event.
    /// - Throws: `OracleError.timeout` with the last view when the canvas does not show `view` within `timeout`.
    func waitForView(_ view: CanvasView, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        var last: CanvasView?
        repeat {
            last = try await status().view
            if last == view { return }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        throw OracleError.timeout(waitingFor: "the view \(view)", last: last.map { "\($0)" } ?? "no view")
    }

    /// The newest revision of a scene: its number and digest.
    /// - Throws: `OracleError.failure` (`.notFound` for an unknown scene).
    func head(_ ref: SceneRef) async throws -> RevisionSummary {
        let response = try await answer(.history(ref: ref, limit: 1))
        guard case .history(let revisions) = response, let newest = revisions.first else { throw OracleError.unexpected(response) }
        return newest
    }

    /// Waits until the newest revision of `ref` is above `revision`, and returns it. It waits for the scene event, not on a
    /// timer. A UI edit commits after a 0.4 s pause (`AppModel.scheduleCommit`), so `timeout` must be well above that.
    /// - Throws: `OracleError.timeout` when no newer revision comes within `timeout`.
    func waitForRevision(of ref: SceneRef, after revision: Int, timeout: Duration = .seconds(5)) async throws -> RevisionSummary {
        // Subscribe before the first read, so an event between the read and the wait is not lost.
        let listener: RemoteSceneService
        do { listener = try await RemoteSceneService.connect(socket: socket) } catch { throw OracleError.lost(error) }
        let events = listener.events()
        let current = try await head(ref)
        if current.revision > revision { return current }
        // The child tasks only wait; the service is called again after the group ends, never from a task that is cancelled.
        let newer = await withTaskGroup(of: Int?.self) { group in
            group.addTask {
                for await event in events {
                    if case .sceneChanged(let changed, _, let number, _) = event, changed == ref, number > revision { return number }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        // `events()` sends its subscribe request without waiting, so a commit just before it can come with no event: read the
        // head again in both cases.
        // Keep the listener (and its connection) alive until the wait ends.
        withExtendedLifetime(listener) {}
        let latest = try await head(ref)
        guard newer != nil || latest.revision > revision else {
            throw OracleError.timeout(waitingFor: "a revision of \(ref) above \(revision)", last: "revision \(latest.revision)")
        }
        return latest
    }

    /// The pages of the store, in library order then page order.
    func pages() async throws -> [PageSummary] {
        let response = try await answer(.getPage(key: nil))
        guard case .pages(let pages) = response else { throw OracleError.unexpected(response) }
        return pages
    }

    /// The scenes that match `query`.
    func scenes(_ query: SceneQuery) async throws -> [SceneSummary] {
        let response = try await answer(.findScenes(query))
        guard case .scenes(let scenes, _) = response else { throw OracleError.unexpected(response) }
        return scenes
    }

    /// The node tree of a scene, with the prop paths that each node animates.
    func outline(_ ref: SceneRef) async throws -> SceneOutline {
        let response = try await answer(.getScene(ref: ref, detail: .concise, under: nil, depth: nil, limit: 500))
        guard case .outline(let outline) = response else { throw OracleError.unexpected(response) }
        return outline
    }

    /// The nodes `ids` of a scene, with their timeline tracks.
    func nodes(_ ref: SceneRef, ids: [String]) async throws -> [NodeDetail] {
        let response = try await answer(.getNodes(ref: ref, ids: ids))
        guard case .nodes(let nodes, _, _) = response else { throw OracleError.unexpected(response) }
        return nodes
    }

    /// Creates a scene, as an agent does (the setup of a flow that needs a scene the libraries do not have).
    func create(_ spec: CreateScene) async throws -> SceneSummary {
        let response = try await answer(.createScene(spec))
        guard case .created(let summary) = response else { throw OracleError.unexpected(response) }
        return summary
    }

    /// Shows a page in the app, as an agent does (the setup of a flow that does not test navigation).
    func showPage(_ key: String) async throws {
        let response = try await answer(.showPage(key: key))
        guard case .shown = response else { throw OracleError.unexpected(response) }
    }

    /// Runs one request on a new connection. A `.failure` answer throws.
    /// - Throws: `OracleError.lost` when no connection opens, `OracleError.failure` for a `.failure` answer.
    private func answer(_ request: ControlRequest) async throws -> ControlResponse {
        let service: RemoteSceneService
        do { service = try await RemoteSceneService.connect(socket: socket) } catch { throw OracleError.lost(error) }
        let response = await service.run(request)
        if case .failure(let failure) = response { throw OracleError.failure(failure) }
        return response
    }
}

enum OracleError: Error, CustomStringConvertible {
    case noSocket(path: String)
    case failure(ControlFailure)
    case unexpected(ControlResponse)
    case timeout(waitingFor: String, last: String)
    case lost(Error)

    var description: String {
        switch self {
        case .noSocket(let path): "No control socket answers at \(path)."
        case .failure(let failure): "The app answered a failure: \(failure.code.rawValue): \(failure.message)"
        case .unexpected(let response): "The app gave an unexpected answer: \(response)"
        case .timeout(let what, let last): "Timed out waiting for \(what); last seen: \(last)."
        case .lost(let error): "No connection to the control socket of the test copy: \(error)"
        }
    }
}
