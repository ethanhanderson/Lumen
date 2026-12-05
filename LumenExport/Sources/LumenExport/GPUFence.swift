import Foundation
import Synchronization

/// Completes when a command buffer finishes. `wait()` deliberately ignores task cancellation: GPU work that has been
/// committed cannot be abandoned, and the buffers it writes into must stay alive until it is done.
final class GPUFence: Sendable {
    private struct State {
        var result: Result<Void, ExportError>?
        var waiters: [CheckedContinuation<Void, any Error>] = []
    }
    private let state = Mutex<State>(State())

    func signal(error: (any Error)?) {
        let result: Result<Void, ExportError> = error.map { .failure(.render($0.localizedDescription)) } ?? .success(())
        let waiters = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            state.result = result
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(with: result.mapError { $0 as any Error }) }
    }

    func wait() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let ready = state.withLock { state -> Result<Void, ExportError>? in
                if let result = state.result { return result }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(with: ready.mapError { $0 as any Error }) }
        }
    }
}
