import Foundation

/// An object that a group of undo steps names as their target. `UndoManager` does not retain a target, so `UndoTokens` keeps it.
@MainActor
final class UndoToken {}

/// One `UndoToken` for each key (a frame), so the steps of one frame can leave the undo and redo stacks without the steps of any other
/// frame (`UndoManager.removeAllActions(withTarget:)`).
@MainActor
final class UndoTokens<Key: Hashable> {
    private var tokens: [Key: UndoToken] = [:]

    /// The target for the steps of `key`. The same object each time, until the steps are removed.
    func token(for key: Key) -> UndoToken {
        if let token = tokens[key] { return token }
        let token = UndoToken()
        tokens[key] = token
        return token
    }

    /// Removes the undo and redo steps of `key` from `manager`.
    func removeSteps(for key: Key, from manager: UndoManager?) {
        guard let token = tokens.removeValue(forKey: key) else { return }
        manager?.removeAllActions(withTarget: token)
    }

    /// Removes the undo and redo steps of every key from `manager`.
    func removeAllSteps(from manager: UndoManager?) {
        for token in tokens.values { manager?.removeAllActions(withTarget: token) }
        tokens = [:]
    }
}
