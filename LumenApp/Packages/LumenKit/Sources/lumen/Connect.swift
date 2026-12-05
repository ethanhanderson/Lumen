import Foundation
import LumenComponents
import LumenControl
import LumenEdit
import LumenStore

/// Picks how `lumen` reaches the scenes. It connects PER CALL: nothing is kept between two requests, so the app can start
/// or quit between them (I-APP-DB-2).
enum ServiceConnector {
    /// One gate for the process: the MCP server runs tool calls at the same time, and two edits of one scene must not interleave.
    static let editGate = EditGate()

    /// The store location of this process: `LUMEN_STORE`, `LUMEN_BUNDLE_ID` and `LUMEN_SEED_LIBRARIES` apply.
    static func location(_ environment: [String: String]) -> StoreLocation {
        StoreLocation.resolve(environment: environment, bundleIdentifier: environment["LUMEN_BUNDLE_ID"])
    }

    /// Runs one request.
    /// 1. When the control socket file exists and answers, a `RemoteSceneService` runs this one request (the app owns the store).
    /// 2. Otherwise this process takes the writer lock, runs the request on a `LocalSceneService` with no canvas, `OfflineRenderer`
    ///    and author `.agent`, and closes the database, also when the request fails. A store that has no library stays empty:
    ///    nothing is imported on its own.
    /// - Ensures: never throws; every failure is a `.failure(ControlFailure)`.
    /// - Failure: `.locked` when another process holds the writer lock and the socket does not answer.
    static func run(_ request: ControlRequest, environment: [String: String]) async -> ControlResponse {
        let location = location(environment)
        if let remote = await remoteService(at: location) {
            return await remote.run(request)
        }
        return await runLocally(request, location: location)
    }

    /// The service of the running app, or nil when there is no socket file or nothing answers on it.
    static func remoteService(at location: StoreLocation) async -> RemoteSceneService? {
        guard FileManager.default.fileExists(atPath: location.socketURL.path) else { return nil }
        return try? await RemoteSceneService.connect(socket: location.socketURL)
    }

    /// Opens the store as the writer. `ControlFailure` only.
    static func openStore(_ location: StoreLocation, catalog: ComponentCatalog) throws(ControlFailure) -> SceneDatabase {
        do {
            return try SceneDatabase.open(location, role: .writer, catalog: catalog)
        } catch StoreError.locked(let pid) {
            let holder = pid > 0 ? "process \(pid)" : "another process"
            throw ControlFailure(code: .locked, message: "The scene store \(location.directory.path) is held by the Lumen app or \(holder), and the control socket does not answer.", fix: "Open the Lumen app, or wait until the other lumen command ends, then run the command again.")
        } catch StoreError.io(let text) {
            throw ControlFailure(code: .internalError, message: "The scene store cannot be opened: \(text)", fix: "Check that \(location.directory.path) is a folder that you can write to, then run the command again.")
        } catch {
            throw ControlFailure(code: .internalError, message: "The scene store cannot be opened: \(error.localizedDescription)", fix: "Run the command again. If it fails again, report this message.")
        }
    }

    /// `openStore`, and a short wait when another `lumen` command holds the writer lock for a moment (up to 3 seconds).
    static func openStoreWaiting(_ location: StoreLocation, catalog: ComponentCatalog) async throws(ControlFailure) -> SceneDatabase {
        var attempt = 0
        while true {
            do {
                return try openStore(location, catalog: catalog)
            } catch {
                attempt += 1
                guard error.code == .locked, attempt < 30 else { throw error }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// The catalog that ships with the package. `ControlFailure` only.
    static func shippedCatalog() throws(ControlFailure) -> ComponentCatalog {
        do { return try ComponentCatalog.shipped() } catch {
            throw ControlFailure(code: .internalError, message: "The component catalog cannot be read: \(error.localizedDescription)", fix: "Rebuild lumen. If it fails again, report this message.")
        }
    }

    private static func runLocally(_ request: ControlRequest, location: StoreLocation) async -> ControlResponse {
        await LocalGate.shared.acquire()
        let response = await runOnStore(request, location: location)
        await LocalGate.shared.release()
        return response
    }

    private static func runOnStore(_ request: ControlRequest, location: StoreLocation) async -> ControlResponse {
        do {
            let catalog = try shippedCatalog()
            let database = try await openStoreWaiting(location, catalog: catalog)
            let service = LocalSceneService(store: database, catalog: catalog, canvas: nil, renderer: OfflineRenderer(), author: .agent, storePath: location.directory.path, gate: editGate)
            let response = await service.run(request)
            await database.close()
            return response
        } catch {
            return .failure(error)
        }
    }

    /// The events of the running app, for `lumen watch`: the one long connection of the tool.
    /// - Ensures: connects to the control socket and sends `.subscribe`; yields each event. When the connection is lost, or
    ///   the app is not running, it tries again every second until the app answers; the stream ends only when the caller
    ///   stops reading.
    /// - Ensures: no store is opened and no lock is taken.
    static func watch(environment: [String: String]) -> AsyncStream<ControlEvent> {
        let location = location(environment)
        return AsyncStream { continuation in
            let task = Task {
                while !Task.isCancelled {
                    if let remote = await remoteService(at: location) {
                        await forward(remote, to: continuation)
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Yields each event of `remote` until its connection ends. The service stays alive while the stream is read.
    private static func forward(_ remote: RemoteSceneService, to continuation: AsyncStream<ControlEvent>.Continuation) async {
        defer { withExtendedLifetime(remote) {} }
        for await event in remote.events() { continuation.yield(event) }
    }
}
