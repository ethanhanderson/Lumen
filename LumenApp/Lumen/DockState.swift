import LumenStore

/// What the canvas dock shows: only what the toolbar does not hold. ONE value, computed in ONE place (`AppModel.dockState`), so the
/// dock can be shown in a preview with no model.
///
/// The toolbar holds the names, the frame format and every frame action (`ContentView`, `WindowChrome`). The dock holds what comes
/// and goes with time: the fill progress of a page, and the notice of an agent edit with its Undo.
struct DockState: Equatable {
    /// The page fills: `done` of `total` frames have a picture.
    struct Fill: Equatable {
        var done: Int
        var total: Int
    }

    /// nil when the page does not fill, or has filled for less than 250 ms (the dock shows no flash for a quick fill).
    var fill: Fill?
    var notice: DockNotice?
    /// The editor shows a video scene: the playback bar and the timeline have the bottom, so the notice sits at the top.
    var noticeAtTop = false

    var isEmpty: Bool { fill == nil && notice == nil }
}

/// A short message about a stored edit by an agent. At most one at a time.
struct DockNotice: Equatable, Identifiable {
    var id: Int
    /// The label of the edit.
    var label: String
    /// The frame that the edit changed.
    var ref: SceneRef
    /// The store revision that the edit made.
    var revision: Int
    /// False once another change of the scene came after the edit: the Undo button hides.
    var canUndo = true

    /// The notice hides after this many seconds.
    static let lifetime = 4.0
}
