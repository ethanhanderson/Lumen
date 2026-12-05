import Foundation
import Testing
@testable import LumenControl
@testable import LumenStore

@Suite("ControlServer and RemoteSceneService over a Unix socket", .serialized)
struct SocketTests {
    /// Starts a server and waits until a client can connect.
    private func connect(to socket: URL, service: any SceneService) async throws -> (RemoteSceneService, Task<Void, Error>) {
        let server = ControlServer(service: service, socket: socket)
        let task = Task { try await server.run() }
        for _ in 0..<40 {
            if let client = try? await RemoteSceneService.connect(socket: socket) { return (client, task) }
            try await Task.sleep(for: .milliseconds(50))
        }
        task.cancel()
        throw ControlFailure(code: .unavailable, message: "no server", fix: "")
    }

    @Test("a request goes through the socket and the response comes back with the same meaning")
    func roundTrip() async throws {
        let socket = shortSocketURL()
        let (client, task) = try await connect(to: socket, service: FixedService())
        defer { task.cancel() }
        let response = await client.run(.status)
        guard case .status(let report) = response else { Issue.record("expected status, got \(response)"); return }
        #expect(report.appRunning)
        #expect(report.protocolVersion == ControlProtocol.version)
    }

    @Test("an event that the service pushes reaches a subscribed client")
    func eventReachesSubscriber() async throws {
        let socket = shortSocketURL()
        let service = FixedService()
        let (client, task) = try await connect(to: socket, service: service)
        defer { task.cancel() }
        var events = client.events().makeAsyncIterator()
        let event = ControlEvent.sceneDeleted(testRef)
        // The server subscribes the connection after `events()`; send until the event arrives.
        let sender = Task {
            while !Task.isCancelled {
                service.push(event)
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { sender.cancel() }
        let received = await events.next()
        #expect(received == event)
    }

    @Test("a socket path of 104 bytes or more is a badRequest")
    func longPathIsRefused() async throws {
        let socket = URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 110) + ".sock")
        let server = ControlServer(service: FixedService(), socket: socket)
        await #expect(throws: ControlFailure.self) { try await server.run() }
        do {
            try await server.run()
        } catch let failure as ControlFailure {
            #expect(failure.code == .badRequest)
        }
    }
}
