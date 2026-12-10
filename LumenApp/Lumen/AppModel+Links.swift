import Foundation
import LumenComponents
import LumenControl
import LumenStore

/// One design file in the Edit > Link Copy To menu, with its pages.
struct LinkTargetFile: Identifiable, Equatable {
    /// The library id.
    var id: String
    var name: String
    /// The pages of the file: the page key (`<library>/<category>`) and the page name, in page order.
    var pages: [(key: String, name: String)]

    static func == (lhs: LinkTargetFile, rhs: LinkTargetFile) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.pages.map(\.key) == rhs.pages.map(\.key) && lhs.pages.map(\.name) == rhs.pages.map(\.name)
    }
}

// Linked copies in the app (I-APP-LINK-1). The app makes and ends links only through `SceneService` (`scene.create` with
// `from: .link`, `scene.organize` with `.unlink`), as for every other store change (I-APP-EDIT-4). A changed copy reaches the app
// as `.sceneChanged` (`storeEvent`), never as `LiveCanvas.apply`, so it gets no undo step and no agent notice.
extension AppModel {
    /// The source of the selected frame when it is a linked copy (`PageFrameInfo.link` of the shown page); else nil.
    var selectedFrameLink: SceneRef? {
        fatalError("not implemented")
    }

    /// The source of the open (focused) scene when it is a linked copy; else nil. While it is set the editor takes no edit.
    var openSceneLink: SceneRef? {
        fatalError("not implemented")
    }

    /// Every design file with its pages, in sidebar order, for Edit > Link Copy To. A file the reader app cannot write to is left out.
    var linkTargetFiles: [LinkTargetFile] {
        fatalError("not implemented")
    }

    /// True when Link Copy To can run: a frame is selected, the store is writable, no link request is running.
    var canLinkFrame: Bool {
        fatalError("not implemented")
    }

    /// Makes a linked copy of the selected frame at the end of page `pageKey` (`<library>/<category>`), also in another design file.
    /// The source of the copy is the selected frame, or ITS source when the selected frame is a copy (no chain).
    /// - Ensures: the copy gets the first free id `<source id>-link`, `<source id>-link-2`, ... in the target library and the name of
    ///   the source; on `.created` the app shows the target page and selects the copy; a failure sets `errorMessage`.
    func linkSelectedFrame(toPage pageKey: String) {
        fatalError("not implemented")
    }

    /// Ends the link of the selected frame (`scene.organize` `.unlink`). Does nothing when the frame is not a copy.
    /// - Ensures: on success the mark goes from the frame (the page is read again); a failure sets `errorMessage`.
    func unlinkSelectedFrame() {
        fatalError("not implemented")
    }

    /// Shows the page of the source of the selected copy and selects the source frame. Does nothing when the frame is not a copy.
    func showLinkSource() {
        fatalError("not implemented")
    }

    /// Called by `noteUserEdit` before the debounce when `openSceneLink` is set: the editor shows the stored document again and
    /// `errorMessage` says that the frame is a linked copy of <source> (edit the source, or unlink the frame). No edit goes to the store.
    func refuseEditOfLinkedCopy() {
        fatalError("not implemented")
    }
}
