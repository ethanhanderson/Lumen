import LumenComponents
import LumenEdit

/// The result of a stored undo or revert: the scene as stored, and the change in the form that `SceneEditor.apply`
/// returns, so that the service fills its `EditReport` and the live canvas can show the change.
public struct StoredEdit: Sendable, Equatable {
    /// The scene after the change, with its new summary (revision + 1).
    public var scene: StoredScene
    /// Describes the change from the document before to `scene.document`.
    /// `outcome.document == scene.document` and `outcome.digest == scene.summary.digest`.
    /// `outcome.inverse` is empty when no operation list describes the change (a revert, or the undo of a
    /// revision that has a snapshot); then `outcome.impact == .structure`.
    public var outcome: EditOutcome

    public init(scene: StoredScene, outcome: EditOutcome) {
        self.scene = scene
        self.outcome = outcome
    }
}
