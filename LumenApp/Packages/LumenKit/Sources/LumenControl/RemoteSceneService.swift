import Foundation
import Network
import Synchronization

/// Forwards requests over the app's control socket (one connection). `ServiceConnector` makes one per request; only
/// `lumen watch` keeps one open.
///
/// Transport (Network framework, macOS 26+; a spike proved it on this machine):
/// ```swift
/// typealias Proto = Coder<ControlMessage, ControlMessage, NetworkJSONCoder>
/// try await withNetworkConnection(to: .unix(path: path), using: .parameters { Proto(ControlMessage.self, using: .json) { TCP() } }) { conn in
///     try await conn.send(ControlMessage.request(id: 1, .status))
///     for try await message in conn.messages { ... }
/// }
/// ```
public final class RemoteSceneService: SceneService {
    /// One request that waits for its response, and the timer that ends the wait.
    private struct Pending {
        let continuation: CheckedContinuation<ControlResponse, Never>
        var timer: Task<Void, Never>?
    }

    /// The wait for the response of a read or an edit.
    static let timeoutSeconds = 30
    /// The wait for a `render`, `renderPage` or `library` request, which can run for minutes.
    static let longTimeoutSeconds = 600
    static let lostMessage = "The connection to the Lumen app was lost."

    static func timeoutSeconds(for request: ControlRequest) -> Int {
        switch request {
        case .render, .renderPage, .library: longTimeoutSeconds
        default: timeoutSeconds
        }
    }

    static func timeoutMessage(seconds: Int) -> String {
        "The Lumen app did not answer within \(seconds) seconds."
    }

    private let connection: NetworkConnection<ControlCoder>
    private let pending = Mutex<[Int: Pending]>([:])
    private let nextID = Mutex<Int>(1)
    private let subscribers = Mutex<[Int: AsyncStream<ControlEvent>.Continuation]>([:])
    private let nextSubscriber = Mutex<Int>(0)
    private let subscribed = Mutex<Bool>(false)
    private let closed = Mutex<Bool>(false)
    private let reader = Mutex<Task<Void, Never>?>(nil)

    private init(connection: NetworkConnection<ControlCoder>) {
        self.connection = connection
    }

    deinit {
        reader.withLock { $0?.cancel() }
    }

    /// Opens the connection and starts reading.
    /// - Requires: `socket.path` has fewer than 104 UTF-8 bytes.
    /// - Throws: `ControlFailure(.unavailable)` when nothing answers on `socket`, with a `fix` that says to open Lumen
    ///   or run the command without the app.
    public static func connect(socket: URL) async throws -> RemoteSceneService {
        try ControlSocket.checkPath(socket)
        let failure = ControlFailure(code: .unavailable, message: "Nothing answers on the Lumen control socket \(socket.path).", fix: "Open the Lumen app, or run the command without the app: it then works on the store directly.")
        guard FileManager.default.fileExists(atPath: socket.path) else { throw failure }
        let connection = ControlSocket.makeConnection(to: socket)
        guard await ControlSocket.waitUntilReady(connection) else { throw failure }
        let service = RemoteSceneService(connection: connection)
        service.startReading()
        return service
    }

    /// Reads each message of the connection until it ends. The task holds the service weakly: dropping the service
    /// cancels the task and closes the connection.
    private func startReading() {
        let task = Task { [weak self, connection] in
            do {
                for try await message in connection.messages { self?.receive(message.content) }
            } catch {
                // A read error ends the connection like a close.
            }
            self?.connectionLost()
        }
        reader.withLock { $0 = task }
    }

    private func receive(_ message: ControlMessage) {
        switch message {
        case .response(let id, let response): complete(id, response)
        case .event(let event): emit(event)
        case .request: break
        }
    }

    /// Ends the wait of request `id` with `response`. It does nothing when the request is done already.
    private func complete(_ id: Int, _ response: ControlResponse) {
        let entry = pending.withLock { $0.removeValue(forKey: id) }
        entry?.timer?.cancel()
        entry?.continuation.resume(returning: response)
    }

    private func connectionLost() {
        closed.withLock { $0 = true }
        let waiting = pending.withLock { table -> [Pending] in
            defer { table.removeAll() }
            return Array(table.values)
        }
        for entry in waiting {
            entry.timer?.cancel()
            entry.continuation.resume(returning: Self.lost)
        }
        let streams = subscribers.withLock { table -> [AsyncStream<ControlEvent>.Continuation] in
            defer { table.removeAll() }
            return Array(table.values)
        }
        for stream in streams { stream.finish() }
    }

    private func emit(_ event: ControlEvent) {
        let open = subscribers.withLock { Array($0.values) }
        for continuation in open { continuation.yield(event) }
    }

    private static let lost: ControlResponse = .failure(ControlFailure(code: .unavailable, message: lostMessage, fix: ""))

    /// Sends `request` with a new id and waits for the response with that id.
    /// - Ensures: concurrent calls get their own responses; a lost connection gives `.failure(.unavailable)`
    ///   to every waiting call.
    /// - Ensures: a request that gets no response within 30 seconds (600 for `render` and `library`), or a lost connection after a
    ///   MUTATION was sent (`ControlRequest.mutates`), returns
    ///   `.failure(ControlFailure(code: .unavailable, ...))` whose `fix` says that the outcome is UNKNOWN and to read the
    ///   scene again (`scene.get`, `scene.history`) before the call is sent again. A request that does not mutate and fails the
    ///   same way says that no change was made and to try again.
    public func run(_ request: ControlRequest) async -> ControlResponse {
        let seconds = Self.timeoutSeconds(for: request)
        let id = nextID.withLock { next -> Int in
            defer { next += 1 }
            return next
        }
        let response = await withCheckedContinuation { (continuation: CheckedContinuation<ControlResponse, Never>) in
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                self?.complete(id, .failure(ControlFailure(code: .unavailable, message: Self.timeoutMessage(seconds: seconds), fix: "")))
            }
            let lostAlready = pending.withLock { table -> Bool in
                if closed.withLock({ $0 }) { return true }
                table[id] = Pending(continuation: continuation, timer: timer)
                return false
            }
            if lostAlready {
                timer.cancel()
                continuation.resume(returning: Self.lost)
            } else {
                Task { [weak self] in await self?.transmit(id, request) }
            }
        }
        return Self.withAdvice(response, for: request)
    }

    private func transmit(_ id: Int, _ request: ControlRequest) async {
        do {
            try await connection.send(ControlMessage.request(id: id, request))
        } catch {
            complete(id, Self.lost)
        }
    }

    /// Fills the `fix` of a lost connection or a timeout: UNKNOWN outcome for a mutation, no change for a read.
    static func withAdvice(_ response: ControlResponse, for request: ControlRequest) -> ControlResponse {
        guard case .failure(var failure) = response, failure.code == .unavailable,
              failure.message == lostMessage || failure.message == Self.timeoutMessage(seconds: Self.timeoutSeconds(for: request)) else { return response }
        failure.fix = request.mutates
            ? "The outcome is UNKNOWN: the change may or may not have been applied. Read the scene again (scene.get, scene.history) before you send the call again."
            : "No change was made; try again. If the Lumen app is not running, open it."
        return .failure(failure)
    }

    /// - Ensures: after the first call, the connection has sent `.subscribe`; each server event reaches the stream.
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
        if closed.withLock({ $0 }) {
            continuation.finish()
            return stream
        }
        let first = subscribed.withLock { flag -> Bool in
            defer { flag = true }
            return !flag
        }
        if first { Task { [weak self] in _ = await self?.run(.subscribe) } }
        return stream
    }
}

