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
        guard let ref = selectedFrame else { return nil }
        return pageModel?.frame(for: ref)?.link
    }

    /// The source of the open (focused) scene when it is a linked copy; else nil. While it is set the editor takes no edit.
    var openSceneLink: SceneRef? {
        guard let ref = storeBinding?.ref else { return nil }
        return pageModel?.frame(for: ref)?.link
    }

    /// Every design file with its pages, in sidebar order, for Edit > Link Copy To. Empty when this copy of the app cannot write.
    var linkTargetFiles: [LinkTargetFile] {
        guard !isReadOnly else { return [] }
        return designIndex.files.compactMap { file in
            let pages = designIndex.pages.filter { $0.libraryID == file.id }.map { (key: $0.key, name: $0.title) }
            return pages.isEmpty ? nil : LinkTargetFile(id: file.id, name: file.name, pages: pages)
        }
    }

    /// True when Link Copy To can run: a frame is selected, the store is writable, no Duplicate or link request is running
    /// (they share `isDuplicating`).
    var canLinkFrame: Bool {
        canEditFrame && !isReadOnly && !isDuplicating
    }

    /// The id of link number `number` of `scene`: `<scene>-link`, `<scene>-link-2`, ..., cut as `copyID` cuts.
    nonisolated static func linkID(of scene: String, number: Int) -> String {
        let suffix = number <= 1 ? "-link" : "-link-\(number)"
        var base = String(scene.prefix(max(maxSceneIDLength - suffix.count, 1)))
        while base.count > 1, base.hasSuffix("-") { base.removeLast() }
        return base + suffix
    }

    /// Makes a linked copy of the selected frame at the end of page `pageKey` (`<library>/<category>`), also in another design file.
    /// The source of the copy is the selected frame, or ITS source when the selected frame is a copy (no chain).
    /// - Ensures: the copy gets the first free id `<source id>-link`, `<source id>-link-2`, ... in the target library and the name of
    ///   the source; on `.created` the app shows the target page and selects the copy; a failure sets `errorMessage`.
    func linkSelectedFrame(toPage pageKey: String) {
        guard canLinkFrame, let selected = selectedFrame else { return }
        let parts = pageKey.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return }
        let source = selectedFrameLink ?? selected
        let target = (library: String(parts[0]), category: String(parts[1]))
        isDuplicating = true
        Task {
            await link(source, library: target.library, category: target.category, pageKey: pageKey)
            isDuplicating = false
        }
    }

    private func link(_ source: SceneRef, library: String, category: String, pageKey: String) async {
        guard let service else { return }
        let name = libraries.scene(ref: source)?.document.meta?.name ?? pageModel?.frame(for: source)?.name ?? source.scene
        var refused = Set<String>()
        for _ in 0..<8 {
            var number = 1
            var id = Self.linkID(of: source.scene, number: number)
            while refused.contains(id) || libraries.scene(ref: SceneRef(library: library, scene: id)) != nil {
                number += 1
                id = Self.linkID(of: source.scene, number: number)
            }
            let request = CreateScene(library: library, category: category, id: id, name: name, from: .link(source))
            switch await service.run(.createScene(request), author: .user) {
            case .created(let summary):
                if pageModel?.view?.page != pageKey { await showPage(pageKey) }
                pageModel?.selectWhenPresent(summary.ref)
                return
            case .failure(let failure) where failure.code == .invalid && failure.issues.isEmpty && failure.message.contains("exists already"):
                refused.insert(id)
            case .failure(let failure):
                errorMessage = "The linked copy was not made: \(failure.message)"
                return
            default:
                return
            }
        }
        errorMessage = "The linked copy was not made: no free scene id was found."
    }

    /// Ends the link of the selected frame (`scene.organize` `.unlink`). Does nothing when the frame is not a copy.
    /// - Ensures: on success the mark goes from the frame (the store announces the page again); a failure sets `errorMessage`.
    func unlinkSelectedFrame() {
        guard let ref = selectedFrame, selectedFrameLink != nil, let service else { return }
        Task {
            if case .failure(let failure) = await service.run(.organize(.unlink(ref)), author: .user) {
                errorMessage = "The frame was not unlinked: \(failure.message)"
            }
        }
    }

    /// Shows the page of the source of the selected copy and selects the source frame. Does nothing when the frame is not a copy.
    func showLinkSource() {
        guard let source = selectedFrameLink else { return }
        Task {
            var found = libraries.scene(ref: source)
            if found == nil { found = try? await host?.libraryScene(source) }
            guard let scene = found else {
                errorMessage = "The source \(source) of this linked copy is not in the store."
                return
            }
            let key = "\(scene.libraryID)/\(scene.categoryID)"
            if pageModel?.view?.page != key { await showPage(key) }
            pageModel?.selectWhenPresent(source)
        }
    }

    /// Called by `noteUserEdit` before the debounce when `openSceneLink` is set: the editor shows the stored document again and
    /// `errorMessage` says that the frame is a linked copy of <source> (edit the source, or unlink the frame). No edit goes to the store.
    func refuseEditOfLinkedCopy() {
        guard let ref = storeBinding?.ref, let source = openSceneLink else { return }
        if errorMessage == nil {
            errorMessage = "This frame is a linked copy of \(source), so it takes no edit of its own. Edit the source, or choose Edit > Unlink Frame first."
        }
        Task { await reloadFromStore(ref) }
    }
}
