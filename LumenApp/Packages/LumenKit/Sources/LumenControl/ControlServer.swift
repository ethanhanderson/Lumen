import Foundation
import Network

/// Serves a `SceneService` on a local Unix socket. The app runs one; `RemoteSceneService` connects to it.
///
/// Transport (Network framework, macOS 26+; a spike proved it on this machine):
/// ```swift
/// typealias Proto = Coder<ControlMessage, ControlMessage, NetworkJSONCoder>
/// let p = NWParameters.tcp; p.requiredLocalEndpoint = .unix(path: path)
/// let params = NWParametersBuilder<Proto>.parameters(initialParameters: p) { Proto(ControlMessage.self, using: .json) { TCP() } }
/// let listener = try NetworkListener(using: params)
/// try await listener.run { conn in for try await m in conn.messages { try await conn.send(...) } }
/// ```
public final class ControlServer: Sendable {
    private let service: any SceneService
    private let socket: URL

    public init(service: any SceneService, socket: URL) {
        self.service = service
        self.socket = socket
    }

    /// Serves until the task is cancelled.
    /// - Requires: `socket.path` has fewer than 104 UTF-8 bytes.
    /// - Requires: the calling process HOLDS the writer lock of the store that `service` serves (the app takes it at
    ///   launch). A process that does not hold it must not call `run`: it could delete the live socket of the process that does.
    ///   (A test uses a socket path of its own, so no lock applies to it.)
    /// - Ensures: removes a stale socket file only now, after the Requires line, and before it binds. A socket file that a server
    ///   answers on is NOT removed: `run` throws instead.
    /// - Ensures: the socket file has mode 0600; a folder that `run` has to create has mode 0700.
    /// - Ensures: when it stops, it removes the socket file only if the file is still the one that this `run` bound (same inode).
    /// - Ensures: for each `.request(id, r)` it sends `.response(id, service.run(r))` on the same connection;
    ///   requests of one connection run concurrently.
    /// - Ensures: after a connection sent `.subscribe`, each `ControlEvent` of `service.events()` is sent to it
    ///   as `.event`; a connection that did not subscribe gets no event.
    /// - Throws: `ControlFailure(.badRequest)` for a path of 104 bytes or more; `ControlFailure(.unavailable)`
    ///   when the socket cannot bind, or when another server answers on it ("another Lumen serves this socket").
    public func run() async throws {
        try ControlSocket.checkPath(socket)
        try ControlSocket.prepareDirectory(of: socket)
        try await ControlSocket.removeStale(socket)
        let listener: NetworkListener<ControlCoder>
        do {
            listener = try NetworkListener(using: ControlSocket.serverParameters(for: socket))
        } catch {
            throw cannotBind(error)
        }
        let ownership = SocketOwnership()
        let claiming = Task { await ownership.claim(socket) }
        let service = self.service
        var failure: (any Error)?
        do {
            try await listener.run { connection in
                await ConnectionSession.serve(connection, service: service)
            }
        } catch {
            failure = error
        }
        claiming.cancel()
        await claiming.value
        ownership.release(socket)
        if let failure, !Task.isCancelled { throw cannotBind(failure) }
    }

    private func cannotBind(_ error: any Error) -> ControlFailure {
        ControlFailure(code: .unavailable, message: "The control socket \(socket.path) cannot be served: \(error.localizedDescription)", fix: "Make sure that the folder exists and is writable and that no other process listens on the path, then start the server again.")
    }
}

/// One accepted connection: reads requests, runs each concurrently, and pushes events after `.subscribe`.
enum ConnectionSession {
    /// Returns when the peer closes the connection.
    static func serve(_ connection: NetworkConnection<ControlCoder>, service: any SceneService) async {
        await withTaskGroup(of: Void.self) { group in
            var subscribed = false
            do {
                for try await message in connection.messages {
                    guard case .request(let id, let request) = message.content else { continue }
                    if case .subscribe = request, !subscribed {
                        subscribed = true
                        // Open the stream before the response, so that no event after the response is missed.
                        let events = service.events()
                        group.addTask {
                            for await event in events { try? await connection.send(ControlMessage.event(event)) }
                        }
                    }
                    group.addTask {
                        let response = await service.run(request)
                        try? await connection.send(ControlMessage.response(id: id, response))
                    }
                }
            } catch {
                // The peer closed the connection or sent a frame that is not a message.
            }
            group.cancelAll()
        }
    }
}
