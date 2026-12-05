import AppKit
import Foundation
import Observation
import LumenComponents
import LumenControl
import LumenExport
import LumenStore
import UniformTypeIdentifiers

enum CanvasTemplate: String, CaseIterable, Identifiable {
    case blank
    case branding

    var id: String { rawValue }

    var title: String {
        switch self {
        case .blank: "Blank"
        case .branding: "Branding Board"
        }
    }
}

enum ExportKind: Hashable {
    case still
    case video
}

struct SceneListItem: Identifiable, Equatable {
    var id: String
    var title: String
    var url: URL
    var group: String
}

@MainActor
@Observable
final class AppModel {
    var document = SceneTemplates.blank()
    var fileURL: URL?
    /// Saved scenes and recent files, for the File menu. Library scenes are frames of the pages.
    var items: [SceneListItem] = []
    let libraries = LibraryStore()
    /// The page canvas: the shown page, its viewport, the selection, the focus. nil when the store did not open.
    var pageModel: PageModel?
    /// The live editor covers the page canvas: a focused frame, or a scene from a file.
    var showsEditor = false { didSet { syncFileSceneFlag() } }
    /// True while the live editor shows a scene from a file (it is not a frame of any page). Stored, so the sidebar and the title do not
    /// read `libraryScene`, which changes on each stored edit.
    var isFileSceneOpen = false
    /// The live editor drew its first frame of the open scene. The page canvas stops drawing then.
    var focusLiveReady = false
    /// The page canvas is in the window. A focused launch mounts it after its first live frame.
    var pageCanvasMounted = false
    /// The launch started in the page view: `first frame picture` ends the launch (I-APP-RUN-3).
    @ObservationIgnored var launchedInPageView = false
    /// The size of the area of the live editor in points, and its pixel scale. Set by the stage.
    @ObservationIgnored var stageArea = CGSize.zero
    @ObservationIgnored var stageScale = 2.0
    /// The open library scene. nil for a file, a template, or a blank canvas.
    var libraryScene: LibraryScene? { didSet { syncFileSceneFlag() } }
    /// The asset folder of the open scene (`ShaderRenderer.assetDirectory`): the library scene's folder, or for
    /// a file, the folder of the library scene with the same id.
    var assetDirectory: URL?
    var sceneGeneration = 0
    var parameterEdits: [LiveParameterEdit] = []
    /// Playback and audio of an open video scene (`SceneMeta.Kind.video`).
    let playback = PlaybackModel()
    /// Subtitles of the open video scene. `load` runs beside `playback.load`; Save writes `sceneBlock`.
    let subtitles = SubtitleModel()
    /// The keyframe that the timeline panel and the inspector show.
    let timelineSelection = TimelineSelection()
    /// Grows by 1 on each timeline edit, and when the open scene takes a document from the store. The canvas applies the
    /// new document and keeps its clock (unlike `sceneGeneration`, which restarts the scene).
    private(set) var timelineGeneration = 0

    /// The open scene has a new document that no open path set (a stored edit): the canvas applies it without a restart.
    func bumpTimelineGeneration() {
        timelineGeneration += 1
    }
    private var nextEditID = 0
    var errorMessage: String?
    var showExportSheet = false
    var exportKind: ExportKind = .still
    var exportWidth = 1920
    var exportHeight = 1080
    var exportFPS = 30.0
    var exportDuration = 8.0
    var exportFrames = 30
    var stillFormat: StillFormat = .png8
    var stillColor: StillColor = .sRGB
    var videoCodec: VideoJob.Codec = .h264
    var videoContainer: VideoJob.Container = .mp4
    var videoColor: VideoJob.ColorMode = .sdrRec709
    /// Megabits per second. Used by H.264 and HEVC. ProRes ignores it.
    var videoBitrateMbps = 14.0
    var videoKeyframeSeconds = 2.0
    /// True: the video uses `VideoJob.youtubeLive` (CBR at YouTube's rate, 2 s GOP, silent AAC),
    /// and the codec, color, bitrate and keyframe values above do not apply.
    var videoUsesLivePreset = true
    var exportSupersample = 1
    /// 0 = half the canvas, 1 = the canvas size, 2 = double the canvas.
    var resolutionStep = 1.0
    /// 0 = Standard, 1 = High, 2 = Maximum.
    var qualityStep = 1.0
    var exportDelivery = ExportDelivery.web
    var exportAlpha = false
    var isExporting = false
    var exportProgress = 0.0
    var exportDetail = ""
    private var exportTask: Task<Void, Never>?
    private var didStart = false
    /// The scene store of this process. nil when it did not open (the app then reads the library folders).
    @ObservationIgnored var host: SceneHost?
    /// The one service of the app: store edits, the control socket, undo. nil for a read-only store or no store.
    @ObservationIgnored var service: LocalSceneService?
    /// What the store holds for the open library scene. nil for a file, a template, or a scene of a read-only store.
    @ObservationIgnored var storeBinding: StoreBinding?
    @ObservationIgnored var commitTask: Task<Void, Never>?
    /// The commit that runs now, so a scene switch, Save and quit can wait for it.
    @ObservationIgnored var inFlightTask: Task<Void, Never>?
    /// The undo and redo runs of the Edit menu, one after the other.
    @ObservationIgnored var undoChain: Task<Void, Never>?
    /// Grows when a scene is bound to the store: tells an old binding from a new one.
    @ObservationIgnored var bindingEpoch = 0
    /// The window's undo manager (`ContentView`).
    @ObservationIgnored weak var undoManager: UndoManager?
    /// More than 0 while an undo or a redo of the Edit menu runs: the result registers no new step.
    @ObservationIgnored var undoRuns = 0
    /// True once the lists of the File menu were asked for (after the first picture).
    @ObservationIgnored var didRequestLists = false
    /// Grows with each `showPage`: a request that finds another value after its read is not the latest one.
    @ObservationIgnored var pageShowToken = 0
    /// The wait before the canvas size is saved for the next launch (a resize in between starts it again).
    @ObservationIgnored var canvasSizeTask: Task<Void, Never>?
    /// True once the first picture is on screen: the sidebar rows and the canvas dock build then, not before (I-APP-RUN-3, CAVEATS C32).
    var chromeReady = false
    /// The frame that Delete asks about (`confirmationDialog(item:)` in `ContentView`). nil: no question.
    var pendingDelete: SceneRef?
    /// The message above the canvas dock. nil: none.
    var notice: DockNotice?
    /// The newest stored edit of each frame that `applyStored` saw: its revision and label, for the notice of an agent edit (the event has no label).
    @ObservationIgnored var storedEdits: [SceneRef: StoredEdit] = [:]
    /// The newest revision that a `sceneChanged` event named, for each scene. The Undo button of the notice shows only for that revision.
    @ObservationIgnored var newestRevisions: [SceneRef: Int] = [:]
    /// Edits that the Undo button of the notice reversed: their window undo step does nothing (the scene is back already).
    @ObservationIgnored var noticeUndone: Set<StoredEditKey> = []
    /// The stored edit whose window undo step is surely on top of the undo stack. nil: not known (a step of another kind came after it,
    /// or an undo ran). The Undo button of the notice calls the window undo only for this step.
    @ObservationIgnored var topStoreStep: StoredEditKey?
    /// The targets of the window undo steps of stored edits, one for each scene, so one deleted frame loses only its own steps.
    @ObservationIgnored let undoTokens = UndoTokens<SceneRef>()
    /// True while a Duplicate runs: a second press is ignored.
    var isDuplicating = false
    /// The design files and pages in the order of the libraries, as plain values. The sidebar, the title and the page control read
    /// these, not `libraries`, which changes on each stored edit.
    var designIndex = DesignIndex()
    @ObservationIgnored var dockCommands: DockCommands?
    @ObservationIgnored var noticeCounter = 0
    @ObservationIgnored var noticeTask: Task<Void, Never>?

    func start() async {
        guard !didStart else { return }
        didStart = true
        LaunchProfile.mark("start begin")
        AppPaths.ensureDirectories()
        libraries.onStructureChange = { [weak self] in self?.refreshDesignIndex() }
        // `LaunchPipeline.begin()` started this read in `main()`, off the main thread (I-APP-RUN-3). No `await`
        // before the first page is set: see `LaunchPipeline.takeLaunchLibraries()`.
        if !libraries.applyLaunchRead() {
            await libraries.reload()
        }
        startStore()
        LaunchProfile.mark("libraries loaded")
        await openFirstView()
        loadExportDefaults()
        LaunchProfile.mark("start end")
        // The lists of the File menu read a folder: they wait for the first picture (`pageFirstFrame`, `editorIsLive`).
        // A launch that shows no picture reads them after 3 s.
        Task {
            try? await Task.sleep(for: .seconds(3))
            loadListsAfterLaunch()
        }
    }

    /// The page that the canvas shows (`<library id>/<category id>`), nil before the first page.
    var category: String? {
        pageModel?.view?.page
    }

    /// The category of the shown page, if it is in a loaded library.
    var currentCategory: LibraryCategory? {
        libraries.category(id: category)
    }

    /// Read the library folders again (Library > Reload Libraries). The open scene stays open.
    func reloadLibraries() {
        Task { await reloadLibrariesNow() }
    }

    /// Reads the folders, libraries and pages again from the store (off the main actor), then refreshes the design index and the sources of
    /// the page. When the shown page no longer exists (its address changed, or it was deleted), the first readable page shows. A file scene
    /// that is open stays open.
    func reloadLibrariesNow() async {
        await libraries.reload()
        pageModel?.sourcesChanged()
        guard !isFileSceneOpen, let key = category, libraries.category(id: key) == nil else { return }
        // A page that moved to another design file is shown again at its new address; a deleted page gives way to the first page.
        let moved = LibraryStore.currentPageKey(key, in: libraries.libraries)
        for next in [moved].compactMap({ $0 }) + libraries.allCategories.map(\.id) where await showPage(next) { return }
    }

    /// Saved scenes and recent files. The folder is read off the main actor; the list is assigned back on it.
    func reloadLists() {
        let recents = recentPaths()
        Task {
            let next = await Task.detached(priority: .utility) { Self.readLists(recents: recents) }.value
            items = next
        }
    }

    /// The first picture is on screen: the lists of the File menu are read now, not before (I-APP-RUN-3). One time.
    func loadListsAfterLaunch() {
        guard !didRequestLists else { return }
        didRequestLists = true
        LaunchProfile.mark("chrome ready")
        chromeReady = true
        reloadLists()
    }

    nonisolated private static func readLists(recents: [String]) -> [SceneListItem] {
        var next: [SceneListItem] = []
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: AppPaths.scenesDirectory,
            includingPropertiesForKeys: nil
        ) {
            for url in urls where url.lastPathComponent.hasSuffix(".lumen.json") {
                let name = url.deletingPathExtension().deletingPathExtension().lastPathComponent
                next.append(SceneListItem(id: "user:\(name)", title: name, url: url, group: "Saved"))
            }
        }
        for path in recents {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let name = url.deletingPathExtension().deletingPathExtension().lastPathComponent
            next.append(SceneListItem(id: "recent:\(path)", title: name, url: url, group: "Recents"))
        }
        return next
    }

    func open(_ item: SceneListItem) {
        flushCommit()
        do {
            let loaded = try SceneStore.load(from: item.url)
            libraryScene = nil
            sceneGeneration += 1
            parameterEdits = []
            document = loaded
            assetDirectory = assetDirectory(forFile: item.url, documentID: loaded.id)
            fileURL = item.url
            openedScene()
            showFileScene()
            applyCanvasDurationToExport()
            remember(item.url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = AppPaths.scenesDirectory
        panel.message = "Open a .lumen.json scene."
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        flushCommit()
        do {
            let loaded = try SceneStore.load(from: url)
            libraryScene = nil
            sceneGeneration += 1
            parameterEdits = []
            document = loaded
            assetDirectory = assetDirectory(forFile: url, documentID: loaded.id)
            fileURL = url
            openedScene()
            showFileScene()
            applyCanvasDurationToExport()
            remember(url)
            reloadLists()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The asset folder of a file that is not a library scene: its own folder (a thumbnail), a library's
    /// folder for the file, or the folder of the library scene with the same id.
    private func assetDirectory(forFile url: URL, documentID: String) -> URL? {
        LibraryLoader.assetDirectory(forSceneFile: url, sceneID: documentID)
            ?? libraries.assetDirectory(forDocumentID: documentID)
    }

    func newCanvas(_ template: CanvasTemplate) {
        switch template {
        case .blank:
            show(SceneTemplates.blank())
        case .branding:
            if let scene = libraries.scene(id: "ncbf-brand/social/youtube") {
                Task { _ = await focusFrame(SceneRef(library: scene.libraryID, scene: scene.sceneID)) }
                return
            }
            show(SceneTemplates.brandingFallback())
        }
        applyCanvasDurationToExport()
    }

    /// Show a document that has no file yet.
    private func show(_ template: SceneDocument) {
        flushCommit()
        libraryScene = nil
        assetDirectory = nil
        sceneGeneration += 1
        parameterEdits = []
        document = template
        fileURL = nil
        openedScene()
        showFileScene()
    }

    /// Library scenes have no `fileURL`, so Save asks for a path: the library files stay as the generators wrote them.
    func save() {
        if storeBinding != nil {
            // A store scene is saved by the store: Save sends the edit that waits (no panel). Save As writes a file.
            flushCommit()
            return
        }
        if let fileURL, !fileURL.path.contains("/Scenes/Examples/") {
            write(to: fileURL)
            return
        }
        saveAs()
    }

    func saveAs() {
        flushCommit()
        let panel = NSSavePanel()
        panel.directoryURL = AppPaths.scenesDirectory
        panel.nameFieldStringValue = "\(document.id).lumen.json"
        panel.prompt = "Save"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        write(to: url)
    }

    /// YouTube live encoder settings for 1080p30 (support.google.com/youtube/answer/2853702).
    func applyYouTubePreset() {
        exportWidth = 1920
        exportHeight = 1080
        exportFPS = 30
        stillFormat = .png8
        stillColor = .sRGB
        videoCodec = .h264
        videoContainer = .mp4
        videoColor = .sdrRec709
        videoBitrateMbps = 14
        videoKeyframeSeconds = 2
        videoUsesLivePreset = true
        exportSupersample = 1
    }

    var matchesYouTubePreset: Bool {
        exportWidth == 1920 && exportHeight == 1080 && exportFPS == 30
            && stillFormat == .png8 && stillColor == .sRGB
            && videoCodec == .h264 && videoContainer == .mp4 && videoColor == .sdrRec709
            && videoBitrateMbps == 14 && videoKeyframeSeconds == 2 && videoUsesLivePreset && exportSupersample == 1
    }

    /// The preset picker. Setting `true` applies the YouTube live preset.
    var usesYouTubePreset: Bool {
        get { matchesYouTubePreset }
        set { if newValue { applyYouTubePreset() } }
    }

    func openExport() {
        exportKind = presetKind()
        resolutionStep = 1
        qualityStep = 1
        if isVideoScene {
            // A video scene exports H.264 .mp4 at 1080p and its own frame rate by default.
            applyYouTubePreset()
            exportFPS = document.canvas.fps > 0 ? document.canvas.fps : 30
            applyCanvasDurationToExport()
        }
        exportDelivery = exportKind == .video ? .live : .web
        showExportSheet = true
    }

    /// Writes the open scene in the category and scene type, then asks where to save.
    func exportSelectedScene() {
        applyScenePreset()
        confirmExport(storeDefaults: false)
    }

    func confirmExport(storeDefaults: Bool = true) {
        let panel = NSSavePanel()
        let directory = AppPaths.exportDirectory(for: exportKind)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        panel.directoryURL = directory
        panel.canCreateDirectories = true
        switch exportKind {
        case .still:
            panel.nameFieldStringValue = "\(document.id).\(AppExport.fileExtension(stillFormat))"
            panel.allowedContentTypes = [AppExport.contentType(stillFormat)]
        case .video:
            panel.nameFieldStringValue = "\(document.id).\(videoContainer.rawValue)"
            panel.allowedContentTypes = [videoContainer == .mp4 ? .mpeg4Movie : .quickTimeMovie]
        }
        showExportSheet = false
        presentSavePanel(panel, storeDefaults: storeDefaults, attempts: 8)
    }

    /// Waits until the options sheet is gone, then shows the save sheet on the window.
    private func presentSavePanel(_ panel: NSSavePanel, storeDefaults: Bool, attempts: Int) {
        guard let window = windowForSheet() else { return }
        if window.attachedSheet != nil, attempts > 0 {
            DispatchQueue.main.async { [weak self] in
                self?.presentSavePanel(panel, storeDefaults: storeDefaults, attempts: attempts - 1)
            }
            return
        }
        panel.beginSheetModal(for: window) { response in
            let url = response == .OK ? panel.url : nil
            Task { @MainActor in
                guard let url else { return }
                if self.exportKind == .video {
                    let count = Int((self.exportDuration * self.exportFPS).rounded())
                    self.exportFrames = max(count, 1)
                }
                if storeDefaults { self.storeExportDefaults() }
                self.runExport(to: url)
            }
        }
    }

    /// The document window. A sheet uses its parent so the save panel attaches there.
    private func windowForSheet() -> NSWindow? {
        var window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible }
        while let parent = window?.sheetParent {
            window = parent
        }
        return window
    }

    /// One enabled export wins. Else the scene file's render kind decides (`meta.kind`, `renderKind`):
    /// a still scene is a photo, a timed or live scene is a video.
    private func presetKind() -> ExportKind {
        if document.renderKind == .video { return .video }
        let stillOn = document.export.still?.enabled ?? false
        let videoOn = document.export.video?.enabled ?? false
        if stillOn != videoOn {
            return stillOn ? .still : .video
        }
        return document.renderKind == .still ? .still : .video
    }

    private func applyScenePreset() {
        exportKind = presetKind()
        let size = canvasSize(step: 1)
        exportWidth = size.0
        exportHeight = size.1
        exportFPS = document.canvas.fps > 0 ? document.canvas.fps : 30
        applyCanvasDurationToExport()
        exportSupersample = 1
        exportAlpha = false
        if exportKind == .still {
            applyStillMime(document.export.still?.mime)
        } else {
            applyVideoMime(document.export.video?.mime)
        }
    }

    /// The custom sheet writes these values when the user confirms.
    func applyCustomExport() {
        let size = canvasSize(step: resolutionStep)
        exportWidth = size.0
        exportHeight = size.1
        exportFPS = document.canvas.fps > 0 ? document.canvas.fps : 30
        applyCanvasDurationToExport()
        let quality = min(max(Int(qualityStep.rounded()), 0), 2)
        let requested = [1, 2, 4][quality]
        exportSupersample = clampedSupersample(
            width: exportWidth,
            height: exportHeight,
            requested: requested
        )
        switch exportKind {
        case .still:
            applyStillDelivery(exportDelivery)
        case .video:
            applyVideoDelivery(exportDelivery, quality: quality)
        }
    }

    private func canvasSize(step: Double) -> (Int, Int) {
        let scale: Double
        switch Int(step.rounded()) {
        case 0: scale = 0.5
        case 2: scale = 2
        default: scale = 1
        }
        let width = Int((Double(document.canvas.width) * scale).rounded())
        let height = Int((Double(document.canvas.height) * scale).rounded())
        return (evenSize(width), evenSize(height))
    }

    private func evenSize(_ value: Int) -> Int {
        let even = value - (value % 2)
        return min(max(even, 16), 16384)
    }

    private func clampedSupersample(width: Int, height: Int, requested: Int) -> Int {
        var sample = requested
        while sample > 1, width * sample > 16384 || height * sample > 16384 {
            sample /= 2
        }
        return sample
    }

    private func applyStillMime(_ mime: String?) {
        switch mime {
        case "image/jpeg", "image/jpg":
            stillFormat = .jpeg
            stillColor = .sRGB
        case "image/tiff":
            stillFormat = .tiff16
            stillColor = .displayP3
        case "image/heif", "image/heic":
            stillFormat = .heif10
            stillColor = .displayP3
        default:
            stillFormat = .png8
            stillColor = .sRGB
        }
    }

    private func applyVideoMime(_ mime: String?) {
        switch mime {
        case "video/quicktime":
            videoCodec = .h264
            videoContainer = .mov
            videoUsesLivePreset = false
        default:
            videoCodec = .h264
            videoContainer = .mp4
            videoUsesLivePreset = true
        }
        videoColor = .sdrRec709
        videoBitrateMbps = 14
        videoKeyframeSeconds = 2
    }

    private func applyStillDelivery(_ delivery: ExportDelivery) {
        exportAlpha = false
        switch delivery {
        case .web:
            stillFormat = .jpeg
            stillColor = .sRGB
        case .live:
            stillFormat = .png8
            stillColor = .sRGB
        case .archive:
            stillFormat = .tiff16
            stillColor = .displayP3
        case .transparency:
            stillFormat = .png8
            stillColor = .sRGB
            exportAlpha = true
        }
    }

    private func applyVideoDelivery(_ delivery: ExportDelivery, quality: Int) {
        exportAlpha = false
        videoKeyframeSeconds = delivery == .live ? 2 : 5
        videoUsesLivePreset = delivery == .live
        switch delivery {
        case .web:
            videoCodec = .h264
            videoContainer = .mp4
            videoColor = .sdrRec709
            videoBitrateMbps = [5, 8, 12][quality]
        case .live:
            videoCodec = .h264
            videoContainer = .mp4
            videoColor = .sdrRec709
            // The preset takes YouTube's rate for the size and fps. Quality changes only the supersample.
            videoBitrateMbps = Double(VideoJob.youtubeLiveBitrate(height: min(exportWidth, exportHeight), fps: exportFPS)) / 1_000_000
            videoKeyframeSeconds = 2
        case .archive:
            videoCodec = .prores422HQ
            videoContainer = .mov
            videoColor = .sdrRec709
        case .transparency:
            videoCodec = .hevcAlpha
            videoContainer = .mov
            videoColor = .sdrRec709
            exportAlpha = true
        }
    }

    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
        exportDetail = "Export cancelled."
    }

    /// Changes the open scene's timeline (keyframe edits from the timeline panel and the inspector).
    /// - Ensures: `document.timeline` is the edited timeline (nil when it has no track and no marker);
    ///   `timelineGeneration` grows by 1; the canvas shows the new timeline at the current time without a
    ///   restart. The document is marked as changed (not saved).
    func editTimeline(_ edit: (inout SceneTimeline) -> Void) {
        var timeline = document.timeline ?? SceneTimeline()
        edit(&timeline)
        let empty = timeline.tracks.isEmpty && (timeline.markers?.isEmpty ?? true)
        document.timeline = empty ? nil : timeline
        timelineGeneration += 1
        noteUserEdit(label: "Edit Timeline")
    }

    /// Every open path calls this once the document and the asset folder are set.
    private func openedScene() {
        bindStore()
        playback.load(document: document, assetDirectory: assetDirectory)
        subtitles.load(document: document, assetDirectory: assetDirectory)
        timelineSelection.target = nil
        timelineSelection.keyTime = nil
    }

    private var isVideoScene: Bool { document.renderKind == .video }

    /// The loaded audio of a video scene as an export track. nil for another kind or with no audio.
    private func exportAudioTrack() -> AudioTrackSpec? {
        guard isVideoScene else { return nil }
        return AppExport.audioTrack(url: playback.audioURL, start: playback.audioStart, end: playback.audioEnd)
    }

    func setParameter(_ row: SceneParameter, value: JSONValue) {
        SceneParameters.set(value, path: row.nodePath, key: row.key, on: &document)
        noteUserEdit(label: "Change \(row.key)")
        guard !row.key.contains(".") else { return }
        parameterEdits.append(LiveParameterEdit(
            id: nextEditID,
            name: row.key,
            nodeID: row.nodeID,
            value: value
        ))
        nextEditID += 1
    }

    /// Open a library scene: its document (decoded once by `LibraryLoader`), its scene file and its asset folder.
    func openLibrary(_ scene: LibraryScene) {
        flushCommit()
        // The canvas view takes about 90 ms to ask for the scene. Start the photo decodes now, at the size the
        // canvas will draw. Before the first layout the size is not known, and the canvas load does the decodes.
        if let size = canvasPixelSize(for: scene) {
            Task.detached(priority: .userInitiated) {
                EngineAdapter.preloadSceneMedia(scene, renderSize: size)
            }
        }
        document = scene.document
        libraryScene = scene
        assetDirectory = scene.assetDirectory
        fileURL = nil
        sceneGeneration += 1
        parameterEdits = []
        openedScene()
        applyCanvasDurationToExport()
    }

    private func runExport(to url: URL) {
        let document = document
        let kind = exportKind
        let width = exportWidth
        let height = exportHeight
        let fps = exportFPS
        let frames = exportFrames
        let stillFormat = stillFormat
        let stillColor = stillColor
        let videoCodec = videoCodec
        let videoColor = videoColor
        let container = videoContainer
        let bitrate = Int(videoBitrateMbps * 1_000_000)
        let keyframe = max(Int((videoKeyframeSeconds * fps).rounded()), 1)
        let livePreset = videoUsesLivePreset
        let supersample = exportSupersample
        let alpha = exportAlpha
        let libraryScene = libraryScene
        let assetDirectory = assetDirectory
        let audio = exportAudioTrack()
        let subtitleTrack = subtitles.track
        let videoSeconds = isVideoScene ? max(playback.duration, 0.1) : nil
        let audioCache = try? AppPaths.audioCacheDirectory()
        // A store scene carries its parameter values in the document: old live edits must not go on top of it.
        let edits = storeBinding == nil ? parameterEdits : []
        isExporting = true
        exportProgress = 0
        exportDetail = "Export started."
        exportTask = Task.detached {
            do {
                let source = try AppExport.source(document: document, libraryScene: libraryScene, assetDirectory: assetDirectory)
                var mapped = AppExport.edits(edits)
                if kind == .video {
                    mapped += AppExport.hideEdits(document.export.video?.hide ?? [])
                }
                let summary: String
                switch kind {
                case .still:
                    let report = try await StillExporter.export(StillJob(
                        scene: source, output: url, width: width, height: height, time: document.defaultTime,
                        format: stillFormat, color: stillColor, alpha: alpha, supersample: supersample, edits: mapped))
                    summary = "Wrote \(report.output.path) (\(report.format.rawValue), \(report.color.rawValue))."
                case .video:
                    let range: VideoJob.Range = audio != nil
                        ? .audio
                        : .seconds(start: 0, end: videoSeconds ?? Double(frames) / max(fps, 1))
                    var job = livePreset
                        ? VideoJob.youtubeLive(scene: source, output: url, width: width, height: height, fps: fps,
                                               range: range, supersample: supersample, edits: mapped)
                        : VideoJob(
                            scene: source, output: url, width: width, height: height, fps: fps, range: range,
                            codec: videoCodec, container: container, color: videoColor, alpha: alpha, supersample: supersample,
                            bitrate: [.h264, .hevc10, .hevcAlpha].contains(videoCodec) ? bitrate : nil,
                            keyframeInterval: keyframe, edits: mapped)
                    if let audio {
                        // The sound is the scene's audio, not the silent track of the live preset.
                        job.silentAudio = false
                        job.audio = audio
                        job.audioCacheDirectory = audioCache
                    }
                    // Cancel is task cancellation: `cancelExport()` cancels `exportTask` (I-APP-EXP-2).
                    let report = try await VideoExporter.export(job, progress: { step in
                        Task { @MainActor in
                            self.exportProgress = step.fraction
                            self.exportDetail = "Frame \(step.frame) of \(step.total)"
                        }
                    })
                    var text = "Wrote \(report.output.path) (\(report.codec.rawValue), \(job.color.rawValue))."
                    if let subtitleTrack {
                        let seconds = videoSeconds ?? Double(frames) / max(fps, 1)
                        text += Self.sidecarNote(subtitleTrack, videoURL: report.output, duration: seconds)
                    }
                    summary = text
                }
                await MainActor.run {
                    self.isExporting = false
                    self.exportProgress = 1
                    self.exportDetail = summary
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    /// The summary text for the subtitle sidecar. A write error is text here: it must not fail the export.
    nonisolated private static func sidecarNote(_ track: SubtitleTrack, videoURL: URL, duration: Double) -> String {
        do {
            let url = try AppExport.writeSubtitleSidecar(track, videoURL: videoURL, duration: duration)
            return " Subtitles: \(url.lastPathComponent)."
        } catch {
            return " The subtitles file was not written: \(error.localizedDescription)"
        }
    }

    /// Writes the open scene to a file. A store scene is written as a copy: its own document, which the next commit compares
    /// with the store, stays as it is.
    private func write(to url: URL) {
        var copy = document
        if isVideoScene, let audioURL = playback.audioURL {
            copy.audio = SceneAudio(file: audioURL.path, start: playback.audioStart, end: playback.audioEnd)
        }
        if isVideoScene { copy.subtitles = subtitles.sceneBlock }
        do {
            try SceneStore.save(copy, to: url)
            if storeBinding == nil { document = copy }
            fileURL = url
            remember(url)
            reloadLists()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Size and frame rate come from the export settings. Only the length comes from the scene.
    func applyCanvasDurationToExport() {
        if isVideoScene, playback.duration > 0 {
            exportDuration = playback.duration
            exportFrames = max(1, Int((exportDuration * exportFPS).rounded()))
        } else if document.canvas.durationSeconds > 0 {
            exportDuration = document.canvas.durationSeconds
            exportFrames = max(1, Int((exportDuration * exportFPS).rounded()))
        }
    }

    private func remember(_ url: URL) {
        var paths = recentPaths().filter { $0 != url.path }
        paths.insert(url.path, at: 0)
        UserDefaults.standard.set(Array(paths.prefix(12)), forKey: "recent.scenes")
    }

    private func recentPaths() -> [String] {
        UserDefaults.standard.stringArray(forKey: "recent.scenes") ?? []
    }

    private func loadExportDefaults() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "export.still.width") != nil {
            exportWidth = defaults.integer(forKey: "export.still.width")
        }
        if defaults.object(forKey: "export.still.height") != nil {
            exportHeight = defaults.integer(forKey: "export.still.height")
        }
        if defaults.object(forKey: "export.video.fps") != nil {
            exportFPS = defaults.double(forKey: "export.video.fps")
        }
        if defaults.object(forKey: "export.video.frames") != nil {
            exportFrames = defaults.integer(forKey: "export.video.frames")
        }
        if defaults.object(forKey: "export.video.duration") != nil {
            exportDuration = defaults.double(forKey: "export.video.duration")
        }
        if defaults.bool(forKey: "export.custom") {
            if let raw = defaults.string(forKey: "export.still.format"), let v = StillFormat(rawValue: raw) { stillFormat = v }
            if let raw = defaults.string(forKey: "export.still.color"), let v = StillColor(rawValue: raw) { stillColor = v }
            if let raw = defaults.string(forKey: "export.video.codec"), let v = VideoJob.Codec(rawValue: raw) { videoCodec = v }
            if let raw = defaults.string(forKey: "export.video.container"), let v = VideoJob.Container(rawValue: raw) { videoContainer = v }
            if let raw = defaults.string(forKey: "export.video.color"), let v = VideoJob.ColorMode(rawValue: raw) { videoColor = v }
            if defaults.object(forKey: "export.video.bitrate") != nil { videoBitrateMbps = defaults.double(forKey: "export.video.bitrate") }
            if defaults.object(forKey: "export.video.keyframe") != nil { videoKeyframeSeconds = defaults.double(forKey: "export.video.keyframe") }
            if defaults.object(forKey: "export.video.livePreset") != nil { videoUsesLivePreset = defaults.bool(forKey: "export.video.livePreset") }
        }
    }

    private func storeExportDefaults() {
        let defaults = UserDefaults.standard
        defaults.set(exportWidth, forKey: "export.still.width")
        defaults.set(exportHeight, forKey: "export.still.height")
        defaults.set(exportWidth, forKey: "export.video.width")
        defaults.set(exportHeight, forKey: "export.video.height")
        defaults.set(exportFPS, forKey: "export.video.fps")
        defaults.set(exportFrames, forKey: "export.video.frames")
        defaults.set(exportDuration, forKey: "export.video.duration")
        defaults.set(!matchesYouTubePreset, forKey: "export.custom")
        defaults.set(stillFormat.rawValue, forKey: "export.still.format")
        defaults.set(stillColor.rawValue, forKey: "export.still.color")
        defaults.set(videoCodec.rawValue, forKey: "export.video.codec")
        defaults.set(videoContainer.rawValue, forKey: "export.video.container")
        defaults.set(videoColor.rawValue, forKey: "export.video.color")
        defaults.set(videoBitrateMbps, forKey: "export.video.bitrate")
        defaults.set(videoKeyframeSeconds, forKey: "export.video.keyframe")
        defaults.set(videoUsesLivePreset, forKey: "export.video.livePreset")
    }
}

enum SceneTemplates {
    static func blank() -> SceneDocument {
        SceneDocument(
            id: "blank",
            canvas: CanvasSettings(width: 1920, height: 1080, background: "#1a1a2e"),
            root: SceneNode(
                type: "Group",
                id: "root",
                children: [
                    SceneNode(type: "SolidColor", props: ["color": .string("#1a1a2e")]),
                ]
            ),
            export: ExportBlock(still: ExportToggle(enabled: true, mime: "image/png"), video: ExportToggle(enabled: false))
        )
    }

    static func brandingFallback() -> SceneDocument {
        SceneDocument(
            id: "branding-board",
            canvas: CanvasSettings(
                width: 2560,
                height: 1440,
                colorSpace: "p3-linear",
                toneMapping: "neutral",
                background: "#F2EFE7"
            ),
            root: SceneNode(
                type: "Group",
                id: "youtube-banner",
                children: [
                    SceneNode(type: "SolidColor", id: "plaster-field", props: ["color": .string("#F2EFE7")]),
                ]
            )
        )
    }
}
