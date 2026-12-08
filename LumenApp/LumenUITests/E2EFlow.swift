import Foundation

/// The feature map of the end-to-end tests: each user flow, what the user does, and what must then be true. Each case has
/// one test in `FlowTests` with the same name. A new flow starts here.
enum E2EFlow: String, CaseIterable {
    /// Launch on a fresh store.
    /// Expected: the window shows `CanvasID.root`; the oracle reports `appRunning`, the test store, a scene count above 0,
    /// and a `.page` view.
    case launch

    /// Pick another page with `CanvasID.pagePicker`, then focus one frame (`CanvasID.frame`) and go back (`CanvasID.back`).
    /// Expected: the oracle view is `.page(<picked key>)`, then `.focused(page:sceneID:)`, then `.page(<picked key>)`.
    case pageAndFocus

    /// The flow creates a video scene with one keyed track through the oracle (the libraries have no video scene with keys). In
    /// that focused scene, select one key (`TimelineID.key`), change its value (`KeyframeID.value`), then press Cmd-Z.
    /// Expected: one new revision with author `.user` after the edit; after Cmd-Z the newest revision has the digest of the
    /// revision before the edit (I-APP-EDIT-3, the Edit-menu step; CAVEATS C4).
    case editAndUndo
}
