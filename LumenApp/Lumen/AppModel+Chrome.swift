import AppKit
import Foundation
import LumenComponents
import LumenControl
import LumenStore

/// One row of the sidebar that can be selected.
enum SidebarItem: Hashable {
    /// A design file (a library), by id.
    case library(String)
    /// A scene on disk (`SceneListItem.id`).
    case file(String)
}

/// What one design file row shows, as plain values. The row compares these, so a stored edit (which replaces the library values)
/// does not run the body of any row.
struct DesignFileSummary: Identifiable, Equatable {
    var id: String
    var name: String
    var symbol: String
    var pageCount: Int
    var frameCount: Int
    /// The folder that holds the file, or nil for a file at the top level.
    var folderID: String? = nil
}

/// One folder of design files: its name, its symbol and its files in order. A folder only groups; it is never a page target (I-APP-UI-5).
struct DesignFolderSummary: Identifiable, Equatable {
    var id: String
    var name: String
    var symbol: String
    var files: [DesignFileSummary]
}

/// The design files and their pages as plain values (`AppModel.designIndex`).
struct DesignIndex: Equatable {
    /// Every design file, flat: the folders in order, then the files with no folder.
    var files: [DesignFileSummary] = []
    var folders: [DesignFolderSummary] = []
    /// The files with no folder, in order. The sidebar shows them after the folders.
    var looseFiles: [DesignFileSummary] = []
    var pages: [PageChoice] = []

    func folder(_ id: String?) -> DesignFolderSummary? {
        folders.first { $0.id == id }
    }

    func file(_ id: String?) -> DesignFileSummary? {
        files.first { $0.id == id }
    }

    func pageTitle(_ key: String?) -> String? {
        pages.first { $0.key == key }?.title
    }
}

/// The newest stored edit of one frame that `applyStored` saw.
struct StoredEdit {
    var revision: Int
    var label: String
}

/// A stored edit by scene and revision.
struct StoredEditKey: Hashable {
    var ref: SceneRef
    var revision: Int
}

/// The window chrome as the model drives it: the sidebar of design files, the toolbar page control, the title, the canvas dock, and
/// the commands that follow the selection. The selected design file is DERIVED from the shown page, never stored twice, so
/// `page.show` of an agent moves the sidebar without more code.
extension AppModel {
    // MARK: Design files and pages

    /// The design file (library id) of the shown page. nil before the first page.
    var selectedLibraryID: String? {
        category?.split(separator: "/").first.map(String.init)
    }

    /// Builds `designIndex` from the libraries. It assigns only when the values changed (`LibraryStore.onStructureChange`).
    func refreshDesignIndex() {
        var index = DesignIndex()
        var summaries: [DesignFileSummary] = []
        let known = Set(libraries.folders.map(\.id))
        for library in libraries.libraries {
            // A library that names a folder the store does not have stays at the top level.
            let folderID = library.folderID.flatMap { known.contains($0) ? $0 : nil }
            summaries.append(DesignFileSummary(
                id: library.id, name: library.name, symbol: library.manifest.symbol ?? "square.stack",
                pageCount: library.categories.count, frameCount: library.sceneCount, folderID: folderID))
            index.pages += library.categories.map {
                PageChoice(key: $0.id, title: $0.name, libraryID: library.id, symbol: $0.symbol)
            }
        }
        index.folders = libraries.folders.map { folder in
            DesignFolderSummary(id: folder.id, name: folder.name, symbol: folder.symbol, files: summaries.filter { $0.folderID == folder.id })
        }
        index.looseFiles = summaries.filter { $0.folderID == nil }
        index.files = index.folders.flatMap(\.files) + index.looseFiles
        if index != designIndex { designIndex = index }
    }

    /// The pages of the selected design file, in order, found by library id. The page control and Command-1 to 9 use them.
    var designFilePages: [PageChoice] {
        let id = selectedLibraryID
        return designIndex.pages.filter { $0.libraryID == id }
    }

    /// The scenes on disk for the sidebar: each file once (by its URL), a saved scene before a recent one.
    var sidebarFiles: [SceneListItem] {
        var seen = Set<URL>()
        let saved = items.filter { $0.group == "Saved" }
        let rest = items.filter { $0.group != "Saved" }
        return (saved + rest).filter { seen.insert($0.url.standardizedFileURL).inserted }
    }

    /// The row that the sidebar shows as selected: the open file scene, else the design file of the shown page.
    var sidebarSelection: SidebarItem? {
        if isFileSceneOpen {
            let open = fileURL?.standardizedFileURL
            return sidebarFiles.first { $0.url.standardizedFileURL == open }.map { .file($0.id) }
        }
        return selectedLibraryID.map(SidebarItem.library)
    }

    /// A click on a sidebar row. nil (the `List` deselected a row) is not a choice: the derived selection stays.
    func selectSidebar(_ item: SidebarItem?) {
        // `List` writes its selection again when it reloads. The same row is not a new choice: showing the page
        // again cleared the frame selection about a second after a click (seen 2026-12-02 in a test copy).
        // A design file row of the page that is shown as a page is that case; with a frame or a file scene open it is a choice.
        switch item {
        case .library(let id):
            guard !(id == selectedLibraryID && showsAsPage(category)) else { return }
            Task { await showDesignFile(id) }
        case .file(let id):
            guard item != sidebarSelection, let scene = items.first(where: { $0.id == id }) else { return }
            open(scene)
        case nil:
            break
        }
    }

    /// True when the page `key` is shown AS A PAGE: it is the shown page, no editor covers it, and no frame is focused. Only then is a
    /// choice of this page not a choice (the one rule of the page control, Command-1 to 9, and the sidebar). Otherwise the choice
    /// leaves the editor or the focus and shows the page.
    func showsAsPage(_ key: String?) -> Bool {
        key != nil && key == category && !showsEditor && pageModel?.focusedSceneID == nil
    }

    /// Shows the page that the design file showed last, or its first page.
    func showDesignFile(_ id: String) async {
        guard let library = libraries.libraries.first(where: { $0.id == id }) else { return }
        let last = UserDefaults.standard.string(forKey: PageModel.lastPageKey(library: id))
            .flatMap { LibraryStore.currentPageKey($0, in: libraries.libraries) }
        guard let key = library.categories.first(where: { $0.id == last })?.id ?? library.categories.first?.id else { return }
        guard !showsAsPage(key) else { return }
        await showPage(key)
    }

    /// A choice of the page control. A picker can write its current value again: the page that is shown as a page is not a choice
    /// (`showsAsPage`). A page that a frame or a file scene covers is: the choice shows the page.
    func choosePage(_ key: String) {
        guard !showsAsPage(key) else { return }
        Task { await showPage(key) }
    }

    /// Shows the n-th page (0-based) of the selected design file. Command-1 to 9.
    func showDesignFilePage(_ index: Int) {
        let pages = designFilePages
        guard pages.indices.contains(index) else { return }
        // `choosePage` applies the one rule (`showsAsPage`) for the picker, the sidebar and this command.
        choosePage(pages[index].key)
    }

    // MARK: Title

    /// The name of the file scene that the editor shows. A file name does not change on an edit.
    private var fileSceneName: String {
        fileURL?.deletingPathExtension().deletingPathExtension().lastPathComponent ?? ""
    }

    /// The name of the focused frame, from the page snapshot, not from the open document: an inspector edit does not change it.
    var focusedFrameName: String {
        guard let pages = pageModel, let ref = pages.focusedRef else { return "" }
        return pages.frame(for: ref)?.name ?? ""
    }

    /// The title of the window: the most exact name that no other part of the window shows already (see `WindowChrome`).
    /// - Parameter sidebarShown: the sidebar is on screen, so the selected design file has its name there.
    func windowChrome(sidebarShown: Bool) -> WindowChrome {
        if isFileSceneOpen { return WindowChrome(title: fileSceneName.isEmpty ? "Lumen" : fileSceneName) }
        if let pages = pageModel, let ref = pages.focusedRef ?? pages.selection, let frame = pages.frame(for: ref) {
            return WindowChrome(title: frame.name, subtitle: Self.frameFormat(frame))
        }
        let file = designIndex.file(selectedLibraryID)?.name ?? "Lumen"
        // The sidebar shows the file and the page control shows the page: the toolbar has no title, the window keeps its name.
        guard !sidebarShown else { return WindowChrome(title: file, showsTitle: false) }
        let count = pageModel?.snapshot?.frames.count ?? 0
        return WindowChrome(title: file, subtitle: "\(count) \(count == 1 ? "frame" : "frames")")
    }

    /// "1920 × 1080 · Still".
    static func frameFormat(_ frame: PageFrameInfo) -> String {
        "\(Int(frame.rect.width.rounded())) × \(Int(frame.rect.height.rounded())) · \("\(frame.kind)".capitalized)"
    }

    /// True while a frame is open (or zooms open) or a file scene is open: the toolbar shows Back and no page actions.
    var isFrameOpen: Bool {
        isFileSceneOpen || showsEditor || pageModel?.focusedSceneID != nil
    }

    /// The scene that Copy Scene Reference names: the open frame, else the selected one.
    var referenceTarget: SceneRef? {
        guard !isFileSceneOpen, let pages = pageModel else { return nil }
        return pages.focusedRef ?? pages.selection
    }

    // MARK: Dock

    /// The state of the canvas dock (see `DockState`). `fillVisible` is true once a fill has lasted 250 ms.
    func dockState(fillVisible: Bool) -> DockState {
        var state = DockState(notice: notice)
        if let pages = pageModel, !isFrameOpen, pages.isFilling, fillVisible {
            state.fill = DockState.Fill(done: pages.fillDone, total: pages.fillTotal)
        }
        state.noticeAtTop = showsEditor && document.renderKind == .video
        return state
    }

    /// True when another Lumen holds the store, so this copy cannot save.
    var isReadOnly: Bool {
        host.map { !$0.canWrite } ?? false
    }

    // MARK: Frame commands (the dock and the menus)

    /// The selected frame of the page view, or nil while the editor covers the page or a frame zooms into focus.
    var selectedFrame: SceneRef? {
        guard !showsEditor, let pages = pageModel, pages.focusedSceneID == nil else { return nil }
        return pages.selection
    }

    var canEditFrame: Bool { selectedFrame != nil && service != nil }

    /// Duplicate is possible, and no Duplicate runs.
    var canDuplicateFrame: Bool { canEditFrame && !isDuplicating }

    func focusSelectedFrame() {
        guard let ref = selectedFrame else { return }
        Task { _ = await focusFrame(ref) }
    }

    func copyReferenceTarget() {
        if let ref = referenceTarget { copyReference(ref) }
    }

    func copyReference(_ ref: SceneRef) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(ref)", forType: .string)
    }

    /// The most characters of a scene id (the store's limit is 64).
    nonisolated static let maxSceneIDLength = 63
    /// How many ids Duplicate tries before it gives up.
    private static let duplicateTries = 8

    /// The id of copy number `number` of `scene`: `<scene>-copy`, `<scene>-copy-2`, ... The base is cut so the result has at most
    /// `maxSceneIDLength` characters, and stays a valid id (`^[a-z0-9][a-z0-9-]*$`).
    nonisolated static func copyID(of scene: String, number: Int) -> String {
        let suffix = number <= 1 ? "-copy" : "-copy-\(number)"
        var base = String(scene.prefix(max(maxSceneIDLength - suffix.count, 1)))
        while base.count > 1, base.hasSuffix("-") { base.removeLast() }
        return base + suffix
    }

    /// Duplicates the selected frame: a copy under a free id in the same page. The copy gets its place from the store and becomes
    /// the selection. A second press while one runs is ignored.
    func duplicateSelectedFrame() {
        guard canDuplicateFrame, let ref = selectedFrame else { return }
        isDuplicating = true
        Task {
            await duplicate(ref)
            isDuplicating = false
        }
    }

    private func duplicate(_ ref: SceneRef) async {
        guard let service, let pages = pageModel, let frame = pages.frame(for: ref), let scene = libraries.scene(ref: ref) else { return }
        var refused = Set<String>()
        for _ in 0..<Self.duplicateTries {
            let id = freeCopyID(of: ref, refused: refused)
            let request = CreateScene(
                library: ref.library, category: scene.categoryID, id: id, name: "\(frame.name) copy", from: .duplicate(ref))
            switch await service.run(.createScene(request), author: .user) {
            case .created(let summary):
                pages.selectWhenPresent(summary.ref)
                return
            case .failure(let failure) where Self.isTakenID(failure):
                // Another writer took the id after the libraries were read: the next free id follows.
                refused.insert(id)
            case .failure(let failure):
                errorMessage = "The frame was not duplicated: \(failure.message)"
                return
            default:
                return
            }
        }
        errorMessage = "The frame was not duplicated: no free scene id was found."
    }

    /// The store answers an id in use with `.invalid` and no issue list (`StoreError.duplicate`).
    private nonisolated static func isTakenID(_ failure: ControlFailure) -> Bool {
        failure.code == .invalid && failure.issues.isEmpty && failure.message.contains("exists already")
    }

    private func freeCopyID(of ref: SceneRef, refused: Set<String>) -> String {
        var number = 1
        while true {
            let candidate = Self.copyID(of: ref.scene, number: number)
            if !refused.contains(candidate), libraries.scene(ref: SceneRef(library: ref.library, scene: candidate)) == nil { return candidate }
            number += 1
        }
    }

    /// Asks for the delete of the selected frame (the confirmation dialog shows).
    func requestDeleteSelectedFrame() {
        guard let ref = selectedFrame, canEditFrame else { return }
        pendingDelete = ref
    }

    /// Deletes a frame after the confirmation. The store deletes the scene; the canvas reads the page again.
    func deleteFrame(_ ref: SceneRef) {
        // The page changed, or the frame went, while the question was open: nothing to delete here.
        guard let service, pageModel?.frame(for: ref) != nil else { return }
        Task {
            if case .failure(let failure) = await service.run(.organize(.delete(ref)), author: .user) {
                errorMessage = "The frame was not deleted: \(failure.message)"
            }
        }
    }

    /// The window undo steps that name a deleted frame go away, so Command-Z does not act on a scene that is gone and Redo has no
    /// ghost step.
    func forgetUndoSteps(of ref: SceneRef) {
        undoTokens.removeSteps(for: ref, from: undoManager)
        storedEdits[ref] = nil
        newestRevisions[ref] = nil
        noticeUndone = noticeUndone.filter { $0.ref != ref }
        if topStoreStep?.ref == ref { topStoreStep = nil }
        if pendingDelete == ref { pendingDelete = nil }
        if notice?.ref == ref { clearNotice() }
    }

    // MARK: Notice

    /// A stored edit by an agent arrived (`storeEvent`, with the revision of the edit). The notice shows for a frame of the shown page,
    /// for 4 s. Its Undo reverses exactly this revision, and shows only while it is the newest one of the scene.
    func noteAgentEdit(_ ref: SceneRef, revision: Int) {
        // A linked copy changes only through its source, so it gets no notice and no Undo (I-APP-LINK-1).
        guard let frame = pageModel?.frame(for: ref), frame.link == nil else { return }
        noticeCounter += 1
        let token = noticeCounter
        // The label belongs to this edit: `applyStored` ran for the same revision before the event. Another revision: no stale label.
        let label = storedEdits[ref].flatMap { $0.revision == revision ? $0.label : nil } ?? "Edit Scene"
        notice = DockNotice(id: token, label: label, ref: ref, revision: revision)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(DockNotice.lifetime))
            guard !Task.isCancelled, self?.notice?.id == token else { return }
            self?.notice = nil
        }
    }

    /// A stored change of `ref` arrived: a notice about an older revision of the scene can no longer undo its edit.
    func noteStoredChange(_ ref: SceneRef, revision: Int) {
        noteNewestRevision(ref, revision)
        guard let shown = notice, shown.ref == ref, shown.revision != revision, shown.canUndo else { return }
        notice?.canUndo = false
    }

    /// The newest revision of `ref` that the model saw, from `applyStored` (during the store call) or from the event, whichever is first.
    func noteNewestRevision(_ ref: SceneRef, _ revision: Int) {
        newestRevisions[ref] = max(newestRevisions[ref] ?? revision, revision)
    }

    func clearNotice() {
        noticeTask?.cancel()
        notice = nil
    }

    /// The Undo button of the notice: it makes the scene equal to the revision before the edit that the notice names, through the path of
    /// the window undo steps. It does nothing when another change came after that edit. When the edit is the step on top of the window
    /// undo stack, the button is that step (`UndoManager.undo()`: no step is left over). Otherwise it runs its own revert, and the window
    /// step of the edit is marked to be skipped.
    func undoNoticeEdit() {
        guard let shown = notice, shown.canUndo else { return }
        let (label, ref, revision) = (shown.label, shown.ref, shown.revision)
        guard newestRevisions[ref] == revision, revision >= 1, service != nil else { return }
        clearNotice()
        let key = StoredEditKey(ref: ref, revision: revision)
        if topStoreStep == key, let undoManager, undoManager.canUndo {
            undoManager.undo()
            return
        }
        // The window undo step of this edit stays in the stack; it does nothing now (the scene is back).
        noticeUndone.insert(key)
        let step = StoreUndoStep(ref: ref, label: label, revertTo: revision - 1, opposite: revision)
        let previous = undoChain
        undoChain = Task {
            await previous?.value
            await runStoreUndo(step)
        }
    }
}

/// What the button of the dock does. One object for the life of the model, so the dock compares it by identity and does not run for a
/// fresh closure. The method reads the model at the time of the call.
@MainActor
final class DockCommands {
    private weak var model: AppModel?

    init(model: AppModel? = nil) {
        self.model = model
    }

    func undoNotice() { model?.undoNoticeEdit() }
}

/// What the window title area shows. The rule: a name shows one time in the window.
///
/// - A frame is selected or open: its name, and its format as the subtitle.
/// - Else, the sidebar is hidden: the design file, and the frame count of the page.
/// - Else: no title in the toolbar (the sidebar shows the file, the page control shows the page). The window still has `title` as
///   its name, for the Window menu and Mission Control.
struct WindowChrome: Equatable {
    var title: String
    var subtitle = ""
    var showsTitle = true
}

extension AppModel {
    /// The one `DockCommands` of this model.
    var commands: DockCommands {
        if let dockCommands { return dockCommands }
        let made = DockCommands(model: self)
        dockCommands = made
        return made
    }

    /// Keeps `isFileSceneOpen` true to `showsEditor` and `libraryScene`. It assigns only on a change.
    func syncFileSceneFlag() {
        let open = showsEditor && libraryScene == nil
        if open != isFileSceneOpen { isFileSceneOpen = open }
    }
}
