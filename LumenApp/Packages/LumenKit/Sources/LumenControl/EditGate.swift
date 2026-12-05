import Foundation
import LumenStore

/// Puts the work on one scene in order. A change reaches the store, the canvas and the event stream in one order only when
/// no second change starts between the first change's load and its last effect.
///
/// - Ensures: calls of `run` with equal refs run one at a time, in the order in which they arrived.
/// - Ensures: calls with different refs do not wait for each other.
/// - Lock order (no deadlock): a request that needs a scene turn and a page turn (`LocalSceneService.pageGateKey`) takes the
///   SCENE turn first, then the PAGE turn inside it. No request takes a scene turn while it holds a page turn.
/// - Ensures: a call gives its turn back when its body returns, also when the calling task was cancelled.
public actor EditGate {
    private var busy: Set<SceneRef> = []
    private var waiters: [SceneRef: [CheckedContinuation<Void, Never>]] = [:]

    public init() {}

    /// Runs `body` when every earlier call for `ref` is done.
    public func run<T: Sendable>(_ ref: SceneRef, _ body: @Sendable () async -> T) async -> T {
        await acquire(ref)
        let result = await body()
        release(ref)
        return result
    }

    private func acquire(_ ref: SceneRef) async {
        guard busy.contains(ref) else {
            busy.insert(ref)
            return
        }
        await withCheckedContinuation { waiters[ref, default: []].append($0) }
    }

    private func release(_ ref: SceneRef) {
        guard var queue = waiters[ref], !queue.isEmpty else {
            busy.remove(ref)
            waiters[ref] = nil
            return
        }
        let next = queue.removeFirst()
        waiters[ref] = queue.isEmpty ? nil : queue
        next.resume()
    }
}
