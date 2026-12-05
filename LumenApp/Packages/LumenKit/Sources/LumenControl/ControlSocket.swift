import Foundation
import Network
import Synchronization

/// One JSON `ControlMessage` per frame, over a stream socket (Network framework, macOS 26+).
typealias ControlCoder = Coder<ControlMessage, ControlMessage, NetworkJSONCoder>

enum ControlSocket {
    /// `sockaddr_un.sun_path` holds 104 bytes on macOS; a longer path makes the bind fail silently.
    static let maxPathBytes = 104

    /// - Throws: `ControlFailure(.badRequest)` for a path of 104 bytes or more.
    static func checkPath(_ socket: URL) throws(ControlFailure) {
        let count = socket.path.utf8.count
        guard count < maxPathBytes else {
            throw ControlFailure(code: .badRequest, message: "The socket path has \(count) bytes; a Unix socket path must have fewer than \(maxPathBytes).", fix: "Use a shorter path for the socket, for example one in /tmp.")
        }
    }

    /// Removes a stale socket file at `socket`: one that nothing answers on. It removes nothing else.
    /// - Throws: `ControlFailure(.unavailable)` when a server answers on the socket (another Lumen serves it); the file stays.
    /// - Throws: `ControlFailure(.badRequest)` when the path holds a file that is not a socket.
    static func removeStale(_ socket: URL) async throws(ControlFailure) {
        var info = stat()
        guard lstat(socket.path, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFSOCK else {
            throw ControlFailure(code: .badRequest, message: "A file that is not a socket exists at \(socket.path).", fix: "Choose another socket path, or remove that file yourself.")
        }
        let probe = makeConnection(to: socket)
        if await waitUntilReady(probe) {
            throw ControlFailure(code: .unavailable, message: "another Lumen serves this socket (\(socket.path)).", fix: "Quit the other Lumen app, or use another socket path. This process did not remove the socket.")
        }
        unlink(socket.path)
    }

    /// Creates the folder of the socket with mode 0700 when it does not exist. An existing folder keeps its mode.
    static func prepareDirectory(of socket: URL) throws(ControlFailure) {
        let directory = socket.deletingLastPathComponent()
        guard !FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw ControlFailure(code: .unavailable, message: "The folder \(directory.path) of the control socket cannot be created.", fix: "Create the folder yourself, or use a socket path in a folder that exists.")
        }
    }

    static func serverParameters(for socket: URL) -> NWParametersBuilder<ControlCoder> {
        let initial = NWParameters.tcp
        initial.requiredLocalEndpoint = .unix(path: socket.path)
        return NWParametersBuilder<ControlCoder>.parameters(initialParameters: initial) {
            ControlCoder(ControlMessage.self, using: .json) { TCP() }
        }
    }

    /// Makes a connection to the socket. It is not scoped, and it starts with its first send (`waitUntilReady`).
    static func makeConnection(to socket: URL) -> NetworkConnection<ControlCoder> {
        NetworkConnection(to: .unix(path: socket.path)) { ControlCoder(ControlMessage.self, using: .json) { TCP() } }
    }

    /// True when the connection reaches `.ready` within `seconds`; false when it fails, waits (nothing listens), or is too slow.
    static func waitUntilReady(_ connection: NetworkConnection<ControlCoder>, seconds: Double = 5) async -> Bool {
        let (states, continuation) = AsyncStream<NetworkChannel<ControlCoder>.State>.makeStream()
        connection.onStateUpdate { _, state in continuation.yield(state) }
        continuation.yield(connection.state)
        // A connection starts with its first send, so a ping (request id 0, which no caller uses) starts it. A server that
        // does not listen shows as `.waiting` or `.failed` in the states.
        Task { try? await connection.send(ControlMessage.request(id: 0, .status)) }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await state in states {
                    switch state {
                    case .ready: return true
                    case .failed, .cancelled, .waiting: return false
                    case .setup, .preparing: continue
                    @unknown default: continue
                    }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

/// The socket file that one `ControlServer.run` made, known by its inode. A server unlinks the path only while the path
/// still holds that file: after a restart by another process the path holds a file that is not ours.
final class SocketOwnership: Sendable {
    private let inode = Mutex<ino_t?>(nil)

    /// Waits for the bind to make the file, then records its inode and sets mode 0600 (the Network API has no mode option;
    /// the file is made with the umask of the process, and the folder or the missing write bit of group and others keeps the
    /// gap before this call harmless).
    /// - Ensures: returns after at most `seconds`; records nothing when the file does not appear or is not a socket.
    func claim(_ socket: URL, seconds: Double = 5) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            var info = stat()
            if lstat(socket.path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK {
                chmod(socket.path, 0o600)
                inode.withLock { $0 = info.st_ino }
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Unlinks `socket` only when it is still the file that `claim` recorded.
    func release(_ socket: URL) {
        guard let owned = inode.withLock({ $0 }) else { return }
        var info = stat()
        if lstat(socket.path, &info) == 0, info.st_ino == owned { unlink(socket.path) }
    }
}
