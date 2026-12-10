import Foundation
import LumenComponents
import LumenEdit
import LumenStore

/// The version of the wire messages. A change to a case or a field that an old peer cannot read raises it.
/// JSON forms: `SceneDigest` and `SceneRef` are ONE string each (`"3fa9c01d7be24a60"`, `"library/scene"`); `SceneOp` is
/// one flat object with an `op` key (documented on `SceneOp`). The command table schemas show the same forms.
public enum ControlProtocol {
    public static let version = 1
}

/// The new-scene input of `ControlRequest.createScene`.
public struct CreateScene: Codable, Equatable, Sendable {
    public enum Source: Codable, Equatable, Sendable {
        /// One empty root `Group`.
        case blank(width: Int, height: Int, kind: SceneMeta.Kind)
        /// A copy of another scene under the new id.
        case duplicate(SceneRef)
        case document(SceneDocument)
        /// A linked copy of another scene (I-APP-LINK-1): the store keeps its document equal to the source under the new id and
        /// name (`SceneDatabase.createLink`). `ops` must be empty: a copy takes no edit of its own. The library may be another
        /// library than the library of the source.
        case link(SceneRef)
    }

    public var library: String
    public var category: String
    /// The new scene id. Must pass `LibraryLoader.isValidID` and be unused in `library`.
    public var id: String
    public var name: String
    public var from: Source
    /// Operations applied to the new scene before it is stored. nil = none.
    public var ops: [SceneOp]?

    public init(library: String, category: String, id: String, name: String, from: Source, ops: [SceneOp]? = nil) {
        self.library = library
        self.category = category
        self.id = id
        self.name = name
        self.from = from
        self.ops = ops
    }
}

public enum Organize: Codable, Equatable, Sendable {
    case move(SceneRef, category: String, index: Int?)
    case delete(SceneRef)
    /// Ends the link of a linked copy: it becomes a plain scene with its document (`SceneDatabase.unlink`, I-APP-LINK-1).
    case unlink(SceneRef)
}

public enum LibraryAction: Codable, Equatable, Sendable {
    /// `generatedScenes` maps a scene id to the name of the generator that builds it (`SceneDatabase.importLibrary`).
    /// `path` is a library directory (it has a `library.json`), or a folder directory (it has a `folder.json`): the folder and
    /// every library in it are imported, and the answer is `.importedFolder`.
    case importFolder(path: String, generatedScenes: [String: String])
    case export(id: String, path: String, canonical: Bool = false)
    case drift(id: String, path: String)
    /// Lists the libraries with their scene counts and their folders, and the folders (backs `library.status` with no arguments).
    case status
    /// Sets the whole manifest of a folder of design files (`folder.set`): a new folder, or the new fields of an old one.
    case folderSet(FolderManifest)
    /// Deletes a folder that no library names (`folder.delete`).
    case folderDelete(id: String)
    /// Writes `folder.json` of the folder to the directory `path` (`folder.export`). Answers `.exported`.
    case folderExport(id: String, path: String)
    /// Creates an empty library in a folder (or in none). `path` is the directory of the library: it sets the place of its asset folder.
    case create(manifest: LibraryManifest, folder: String?, path: String)
    /// Reorganizes libraries (`library.organize`).
    case organize(LibraryOrganize)
}

/// What `library.organize` does. A page key is `<library id>/<category id>`.
public enum LibraryOrganize: Codable, Equatable, Sendable {
    /// Moves a page with all its scenes to another library (`SceneDatabase.movePage`).
    case movePage(key: String, to: String, index: Int?)
    /// Removes a page and every scene of it (`SceneDatabase.deletePage`). It cannot be undone.
    case deletePage(key: String)
    /// Removes an empty library (`SceneDatabase.deleteLibrary`).
    case deleteLibrary(id: String)
    /// Puts a library in a folder, or out of every folder when `folder` is nil (`SceneDatabase.setFolder`).
    case setFolder(id: String, folder: String?)
}

/// The answer to `LibraryOrganize`.
public struct LibraryOrganized: Codable, Equatable, Sendable {
    /// `movePage`, `deletePage`, `delete` or `setFolder`.
    public var action: String
    /// The page key, or the library id, that the action was about.
    public var subject: String
    /// `movePage`: the page key after the move. `setFolder`: the folder id (nil: no folder). nil otherwise.
    public var destination: String?
    /// The number of scenes that moved or were removed.
    public var scenes: Int

    public init(action: String, subject: String, destination: String?, scenes: Int) {
        self.action = action
        self.subject = subject
        self.destination = destination
        self.scenes = scenes
    }
}

/// The answer to an import of a folder directory: the folder, and one report for each library in it.
public struct FolderImportReport: Codable, Equatable, Sendable {
    public var folder: String
    /// One report for each library directory of the folder, in the order of the directory names.
    public var libraries: [ImportReport]
    /// `["folder.json"]` when the file and the store both changed (the store keeps its folder), else empty.
    public var conflicts: [String]

    public init(folder: String, libraries: [ImportReport], conflicts: [String]) {
        self.folder = folder
        self.libraries = libraries
        self.conflicts = conflicts
    }
}

/// The result of a `LibraryAction`.
public enum LibraryResult: Codable, Equatable, Sendable {
    case imported(ImportReport)
    /// The answer to an import of a folder directory.
    case importedFolder(FolderImportReport)
    /// The paths written, relative to the folder.
    case exported([String])
    case drift([LibraryDrift])
    /// The libraries (each with its `folderID`) and the folders.
    case status([LibrarySummary], folders: [FolderSummary])
    /// The answer to `folderSet`: the folder as stored.
    case folder(FolderSummary)
    case folderDeleted(String)
    /// The answer to `create`.
    case created(LibrarySummary)
    case organized(LibraryOrganized)
}

/// One call. The CLI and the MCP server build these from the command table; the socket carries them.
public enum ControlRequest: Codable, Equatable, Sendable {
    case status
    case findScenes(SceneQuery)
    case getScene(ref: SceneRef, detail: OutlineDetail, under: String?, depth: Int?, limit: Int)
    case getNodes(ref: SceneRef, ids: [String])
    /// nil = every component type.
    case describeComponents(types: [String]?)
    case editScene(ref: SceneRef, edit: SceneEdit, dryRun: Bool)
    case createScene(CreateScene)
    /// Focuses the frame of this scene in the app: the canvas shows that scene alone and it runs live (`LiveCanvas.focus`).
    /// The name stays `openScene` on the wire so that an old agent keeps working.
    case openScene(SceneRef)
    case render(ref: SceneRef, time: Double?, maxEdge: Int)
    case history(ref: SceneRef, limit: Int)
    /// Reverses the newest revision of the scene as a new revision; with `revision`, makes the scene equal to that
    /// revision instead (`SceneStoring.revert`). `expectedDigest` is the digest that the caller read; a scene that has
    /// another digest gives `.failure(.conflict)` and changes nothing. The response is `.edit(EditReport)`.
    case undo(ref: SceneRef, expectedDigest: SceneDigest, revision: Int?)
    case organize(Organize)
    case library(LibraryAction)
    /// Reads one page (`"<library id>/<category id>"`) with its frames, their rectangles (the automatic grid at the default aspect) and its digest.
    /// `key == nil` lists every page of every library as `.pages`, with no frames (a page list).
    /// Answers `.page(PageSnapshot)`, or `.pages([PageSummary])` for nil.
    case getPage(key: String?)
    /// Shows a page in the app with every frame fitted in the view. Answers `.shown(CanvasView)`.
    case showPage(key: String)
    /// A picture of the whole page: every frame in the automatic grid on a neutral background. `maxEdge` is the longer edge in pixels,
    /// 16 to 4096. Answers `.pageImage`. The picture always comes from `SceneRendering.png(ofPage:scenes:maxEdge:)`, so it is the
    /// same with the app open or closed.
    case renderPage(key: String, maxEdge: Int)
    /// Asks the server to send `ControlEvent`s on this connection.
    case subscribe
}

/// What a mutation did, stated as ground truth (I-APP-CTL-2).
public struct EditReport: Codable, Equatable, Sendable {
    public var ref: SceneRef
    /// The digest after the edit. Use it as `expectedDigest` of the next edit.
    public var digest: SceneDigest
    public var revision: Int
    /// The number of operations applied.
    public var applied: Int
    public var changedNodes: [String]
    public var impact: EditImpact
    /// True only after the store committed the change. false on a dry run.
    public var persisted: Bool
    /// True only when `LiveCanvas.apply` returned true: the canvas holds the committed document for that frame and a render of
    /// that frame is queued or done.
    public var live: Bool
    /// True when the app registered an undo step. `scene.undo` still works from the store history when false.
    public var undoable: Bool
    public var dryRun: Bool
    /// Notes for the caller. Holds `"generated scene: a generator will overwrite this edit"` when the scene origin is
    /// `.generated` (also on a dry run); empty otherwise.
    public var warnings: [String]

    public init(ref: SceneRef, digest: SceneDigest, revision: Int, applied: Int, changedNodes: [String], impact: EditImpact, persisted: Bool, live: Bool, undoable: Bool, dryRun: Bool, warnings: [String]) {
        self.ref = ref
        self.digest = digest
        self.revision = revision
        self.applied = applied
        self.changedNodes = changedNodes
        self.impact = impact
        self.persisted = persisted
        self.live = live
        self.undoable = undoable
        self.dryRun = dryRun
        self.warnings = warnings
    }
}

public struct StatusReport: Codable, Equatable, Sendable {
    public var appRunning: Bool
    /// The focused frame of the canvas, or nil (no app, or the app shows a page, or a scene from a file).
    /// Kept so that an agent that knows only `openScene` keeps working: it equals the scene of `view` when `view` is `.focused`.
    public var openScene: SceneRef?
    /// What the canvas shows now. nil when there is no app, or the app shows a scene from a file.
    public var view: CanvasView?
    public var storePath: String
    public var sceneCount: Int
    public var catalogVersion: Int
    public var protocolVersion: Int

    public init(appRunning: Bool, openScene: SceneRef?, view: CanvasView? = nil, storePath: String, sceneCount: Int, catalogVersion: Int, protocolVersion: Int) {
        self.appRunning = appRunning
        self.openScene = openScene
        self.view = view
        self.storePath = storePath
        self.sceneCount = sceneCount
        self.catalogVersion = catalogVersion
        self.protocolVersion = protocolVersion
    }
}

/// A failed call. `fix` tells an agent what to do next.
public struct ControlFailure: Error, Codable, Equatable, Sendable {
    public enum Code: String, Codable, Sendable {
        case notFound, conflict, invalid, locked, unavailable, badRequest, internalError
    }

    public var code: Code
    public var message: String
    public var fix: String
    public var issues: [SceneIssue]
    /// For `.conflict`: the digest that the scene has now.
    public var actualDigest: SceneDigest?

    public init(code: Code, message: String, fix: String, issues: [SceneIssue] = [], actualDigest: SceneDigest? = nil) {
        self.code = code
        self.message = message
        self.fix = fix
        self.issues = issues
        self.actualDigest = actualDigest
    }
}

/// One result. A `.failure` can answer any request.
public enum ControlResponse: Codable, Equatable, Sendable {
    case status(StatusReport)
    case scenes([SceneSummary], total: Int)
    case outline(SceneOutline)
    /// `missing` lists the requested ids that no node has.
    case nodes([NodeDetail], digest: SceneDigest, missing: [String])
    case components(ComponentCatalog)
    case edit(EditReport)
    case created(SceneSummary)
    case opened(SceneRef)
    /// The answer to `getPage(key:)` with a key.
    case page(PageSnapshot)
    /// The answer to `getPage(key: nil)`: one summary for each page, in library order then page order.
    case pages([PageSummary])
    /// The answer to `showPage`: what the canvas shows now (`.page(key)`).
    case shown(CanvasView)
    /// The answer to `render`: a PNG with the scene digest.
    case image(png: Data, width: Int, height: Int, digest: SceneDigest)
    /// The answer to `renderPage`: a PNG with the digest of the page that it shows.
    case pageImage(png: Data, width: Int, height: Int, digest: PageDigest)
    case history([RevisionSummary])
    case organized
    case library(LibraryResult)
    case subscribed
    case failure(ControlFailure)
}

/// A change that the server pushes to a subscribed connection.
public enum ControlEvent: Codable, Equatable, Sendable {
    case sceneChanged(ref: SceneRef, digest: SceneDigest, revision: Int, author: EditAuthor)
    case sceneCreated(SceneSummary)
    case sceneDeleted(SceneRef)
    case sceneOpened(SceneRef)
    /// The scene list of a page, or the size of one of its frames, changed (create, move, delete, a canvas size change, an import). `digest` is the page digest after the change.
    case pageChanged(key: String, digest: PageDigest)
    /// A folder, a library, or a whole page was created, changed, put in a folder, moved to another library or deleted, or an import
    /// added one (I-APP-DB-4). A client reads the folders, libraries and pages again. The scene events of the scenes that such a
    /// change moved or removed are NOT sent (a page can hold hundreds of scenes); `pageChanged` follows for the page that arrived.
    case librariesChanged
}

/// The socket envelope: one JSON message per frame. Ids match a response to its request.
public enum ControlMessage: Codable, Equatable, Sendable {
    case request(id: Int, ControlRequest)
    case response(id: Int, ControlResponse)
    case event(ControlEvent)
}

extension ControlRequest {
    /// True when the request can change the store, the open scene of the app, or a folder on disk. False for a request that only
    /// reads: `status`, `findScenes`, `getScene`, `getNodes`, `describeComponents`, `history`, `render`, `subscribe`, `getPage`, `renderPage`,
    /// `library(.status)`, `library(.drift)`, a `canonical` export and a `dryRun` edit.
    /// `RemoteSceneService` uses it to say whether a lost call may have had an effect. It matches `Command.readOnly`.
    public var mutates: Bool {
        switch self {
        case .status, .findScenes, .getScene, .getNodes, .describeComponents, .history, .render, .subscribe, .getPage, .renderPage:
            return false
        case .editScene(_, _, let dryRun):
            return !dryRun
        case .createScene, .openScene, .undo, .organize, .showPage:
            return true
        case .library(let action):
            switch action {
            case .importFolder, .folderSet, .folderDelete, .folderExport, .create, .organize: return true
            case .export(_, _, let canonical): return !canonical
            case .drift, .status: return false
            }
        }
    }
}

/// One page in a page list: what an agent needs to choose a page, with no frames.
public struct PageSummary: Codable, Equatable, Sendable {
    /// `<library id>/<category id>`: the key that `getPage`, `showPage` and `renderPage` take.
    public var key: String
    public var library: String
    /// The category name.
    public var name: String
    public var media: CategoryManifest.Media
    public var frameCount: Int
    public var digest: PageDigest

    public init(key: String, library: String, name: String, media: CategoryManifest.Media, frameCount: Int, digest: PageDigest) {
        self.key = key
        self.library = library
        self.name = name
        self.media = media
        self.frameCount = frameCount
        self.digest = digest
    }
}

extension CanvasView {
    /// The scene that the canvas shows alone, or nil for a page view. The library comes from the page key (a library id holds no `/`).
    /// - Ensures: `.focused(page: "lib/cat", sceneID: "s")` gives `lib/s`; `.page` gives nil.
    public var focusedRef: SceneRef? {
        guard case .focused(let page, let sceneID) = self, let slash = page.firstIndex(of: "/") else { return nil }
        return SceneRef(library: String(page[..<slash]), scene: sceneID)
    }
}
