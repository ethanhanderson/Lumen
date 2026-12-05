import Foundation

/// Lets one local request at a time hold the store in this process. The MCP server runs tool calls at the same time; each
/// call takes the writer lock on its own, so two of them would meet `StoreError.locked` from this very process.
actor LocalGate {
    static let shared = LocalGate()

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Waits for its turn. Turns go in the order of the calls.
    func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Gives the turn to the next caller, or frees the gate.
    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
