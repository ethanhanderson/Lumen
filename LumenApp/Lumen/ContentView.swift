import LumenComponents
import LumenStore
import SwiftUI

/// The window: a sidebar of design files, and the detail: the page canvas, and over it the live editor when a frame is focused or a
/// scene from a file is open, and over both the canvas dock (`CanvasDock`).
struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    /// The sidebar stays hidden or shown as the user left it.
    @AppStorage("sidebar.hidden") private var sidebarHidden = false

    var body: some View {
        @Bindable var model = model
        let visibility = Binding<NavigationSplitViewVisibility>(
            get: { sidebarHidden ? .detailOnly : .all },
            set: { sidebarHidden = $0 == .detailOnly })
        NavigationSplitView(columnVisibility: visibility) {
            DesignSidebar()
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 300)
        } detail: {
            detail
        }
        // The window's undo manager takes one step for each stored edit (`AppModel.applyStored`).
        .onChange(of: undoManager, initial: true) { _, manager in
            model.undoManager = manager
        }
        .task { await model.start() }
        .alert("Lumen", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .confirmationDialog("Delete Frame", item: $model.pendingDelete) { ref in
            Button("Delete", role: .destructive) { model.deleteFrame(ref) }
        } message: { ref in
            Text("Delete \(model.pageModel?.frame(for: ref)?.name ?? ref.scene)? This cannot be undone.")
        }
        .sheet(isPresented: $model.showExportSheet) {
            ExportSheet()
        }
        .sheet(isPresented: $model.isExporting) {
            ExportProgressSheet()
        }
    }

    private var detail: some View {
        ZStack {
            if model.pageCanvasMounted, let pages = model.pageModel {
                PageCanvasHost(pages: pages)
            }
            if model.showsEditor {
                editor
            }
        }
        .overlay { CanvasDockHost() }
        // Escape. The shortcut is on a button in the content, not on the toolbar Back button: a key equivalent of a toolbar item
        // did not run (seen 2026-12-04 in a test copy).
        .background {
            if model.isFrameOpen {
                Button("Back") { model.leaveFocus() }
                    .keyboardShortcut(.cancelAction)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .windowChrome(model.windowChrome(sidebarShown: !sidebarHidden))
        .toolbar { toolbar }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        // All toolbar items are added in one step after the first picture (`AppModel.chromeReady`). In the first layout they cost about
        // 50 ms of launch time (CAVEATS C32, measured 2026-12-02: median 441 ms against 493 ms, 9 interleaved runs).
        if model.chromeReady {
            toolbarItems
        }
    }

    /// The toolbar, leading to trailing. Each group is one shared glass shape; a fixed spacer divides two groups.
    ///
    /// - navigation: Back, while a frame or a file scene is open.
    /// - principal: the page control, in the page view.
    /// - the frame actions (symbols): Duplicate and Delete in the page view, and Export. The system gives Export a glass shape of its
    ///   own, because it is a button with a menu. They stay in place with no selection, disabled, so the toolbar does not move when
    ///   the selection changes.
    /// - the one primary action of the page view: Focus, alone and prominent.
    ///
    /// The editor of a video scene adds its panel toggles as one more group (`VideoEditorLayout`). Each item is a menu command too
    /// (`LumenApp`).
    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        let open = model.isFrameOpen
        if open {
            ToolbarItem(placement: .navigation) {
                Button("Back", systemImage: "chevron.backward") { model.leaveFocus() }
                    .help("Back to the page (Escape)")
                    .accessibilityIdentifier(CanvasID.back)
            }
        }
        // No control while the design file has no pages (during a reload): an empty picker would show.
        if model.pageModel != nil, !model.showsEditor, !model.designFilePages.isEmpty {
            ToolbarItem(placement: .principal) {
                PageControl()
            }
            .visibilityPriority(.high)
        }
        if model.isReadOnly {
            ToolbarItem(placement: .primaryAction) {
                ReadOnlyButton()
            }
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        // In a narrow window the toolbar keeps Focus and the page control longest, and Duplicate and Delete go first.
        if !open {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicateSelectedFrame() }
                    .help("Duplicate the frame (Command-D)")
                    .disabled(!model.canDuplicateFrame)
                Button("Delete", systemImage: "trash") { model.requestDeleteSelectedFrame() }
                    .help("Delete the frame (Command-Delete)")
                    .disabled(!model.canEditFrame)
            }
            .visibilityPriority(.low)
        }
        ToolbarItem(placement: .primaryAction) {
            ExportMenu()
        }
        if !open {
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button("Focus") { model.focusSelectedFrame() }
                    .buttonStyle(.glassProminent)
                    .help("Open the frame in the live editor (Return)")
                    .disabled(model.selectedFrame == nil)
            }
            .visibilityPriority(.high)
        }
    }

    /// The live editor over the canvas. Its background turns opaque when the scene has drawn its first live frame: until then
    /// the page canvas shows the zoomed frame under it.
    private var editor: some View {
        VideoEditorLayout()
            .background { if model.focusLiveReady { Rectangle().fill(.background) } }
    }
}

/// Export of the open scene or the selected frame. A click exports with the stored settings; the menu has the options and the
/// scene reference.
private struct ExportMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu("Export", systemImage: "arrow.up.document") {
            Button("Export…", systemImage: "arrow.up.document") { model.exportFrame(custom: false) }
            Button("Custom Export…", systemImage: "slider.horizontal.3") { model.exportFrame(custom: true) }
            Divider()
            Button("Copy Scene Reference", systemImage: "doc.on.doc") { model.copyReferenceTarget() }
                .disabled(model.referenceTarget == nil)
        } primaryAction: {
            model.exportFrame(custom: false)
        }
        .help("Export the open scene, or the selected frame")
        .accessibilityLabel("Export")
        .disabled(!model.canExport)
    }
}

/// Shows that another Lumen holds the store. A click says what that means.
private struct ReadOnlyButton: View {
    @State private var isShown = false

    var body: some View {
        Button("Read Only", systemImage: "lock.fill") { isShown.toggle() }
            .help("Read only: another Lumen has the store")
            .popover(isPresented: $isShown, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Read Only")
                        .font(.headline)
                    Text("Another Lumen has the store open. This window cannot save changes.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding()
                .frame(width: 260, alignment: .leading)
            }
    }
}

private extension View {
    /// The window name, and the title and the subtitle in the toolbar when `chrome` shows them (`WindowChrome`).
    func windowChrome(_ chrome: WindowChrome) -> some View {
        navigationTitle(chrome.title)
            .navigationSubtitle(chrome.subtitle)
            .toolbar(removing: chrome.showsTitle ? nil : .title)
    }
}

/// The page canvas with the frame names over it.
private struct PageCanvasHost: View {
    @Environment(AppModel.self) private var model
    let pages: PageModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            PageCanvasView(
                model: pages,
                sources: model,
                onFocus: { ref in Task { _ = await model.focusFrame(ref) } },
                onDelete: { model.requestDeleteSelectedFrame() },
                onFirstFrame: { model.pageFirstFrame() },
                endsLaunch: model.launchedInPageView)
            FrameLabels(frames: pages.frames, viewport: pages.viewport, selection: pages.selection, hovered: pages.hovered)
        }
    }
}

/// The canvas with the floating playback bar, and for a video scene the timeline under it, and the keyframe
/// inspector beside it. The canvas keeps its place in the stack, so toggling the panels does not reload it.
private struct VideoEditorLayout: View {
    @Environment(AppModel.self) private var model
    @State private var showTimeline = true
    @State private var showInspector = true
    @State private var dockHeight = 300.0
    @State private var dragStartHeight: Double?

    private let dockRange = 160.0...700.0

    var body: some View {
        let isVideo = model.document.renderKind == .video
        VStack(spacing: 0) {
            CanvasEditorView()
                .overlay { if isVideo { SubtitleOverlay() } }
                .playbackBarOverlay(isEnabled: isVideo)
            if isVideo && showTimeline {
                resizeHandle
                TimelinePanel()
                    .frame(height: dockHeight)
                    .background(.background)
                    .clipped()
            }
        }
        .inspector(isPresented: Binding(get: { isVideo && showInspector }, set: { showInspector = $0 })) {
            KeyframeInspector()
                .inspectorColumnWidth(min: 240, ideal: 280, max: 360)
        }
        .toolbar {
            if isVideo {
                ToolbarSpacer(.fixed, placement: .primaryAction)
                ToolbarItemGroup(placement: .primaryAction) {
                    Toggle("Timeline", systemImage: "waveform.path", isOn: $showTimeline)
                        .help("Show or hide the timeline")
                    Toggle("Keyframe Inspector", systemImage: "sidebar.trailing", isOn: $showInspector)
                        .help("Show or hide the keyframe inspector")
                }
            }
        }
    }

    private var resizeHandle: some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(height: 9)
                    .contentShape(Rectangle())
                    .pointerStyle(.rowResize)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = dragStartHeight ?? dockHeight
                                dragStartHeight = start
                                dockHeight = min(dockRange.upperBound, max(dockRange.lowerBound, start - value.translation.height))
                            }
                            .onEnded { _ in dragStartHeight = nil }
                    )
            }
    }
}

private struct FadingCanvas: View, Animatable {
    @Environment(AppModel.self) private var model
    var progress: Double
    var incoming: Bool
    var fading: Bool
    var amount: Double
    var plate: CanvasPlate
    var onFirstFrame: (() -> Void)?
    var onLive: (() -> Void)?

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let opacity = incoming ? progress : (1 - progress)
        let blur = fading ? (incoming ? (1 - progress) * amount : progress * amount) : 0
        MetalCanvasView(
            hex: StubRenderer.displayHex(for: plate.document),
            document: plate.document,
            libraryScene: plate.libraryScene,
            assetDirectory: plate.assetDirectory,
            sceneGeneration: plate.sceneGeneration,
            parameterEdits: plate.parameterEdits,
            // A video scene shows the playback clock's time; other kinds keep their own clock.
            playbackClock: plate.document.renderKind == .video ? model.playback.clock : nil,
            audioAnalysis: plate.document.renderKind == .video ? model.playback.analysis : nil,
            timelineGeneration: plate.timelineGeneration,
            opacity: opacity,
            blur: blur,
            // The outgoing scene holds its last frame while it fades out, so the GPU draws one live scene.
            frozen: !incoming,
            onFirstFrame: onFirstFrame,
            onLive: onLive
        )
    }
}

private struct CanvasPlate: Identifiable {
    var slot = UUID()
    var id: UUID { slot }
    var document: SceneDocument
    var libraryScene: LibraryScene?
    var assetDirectory: URL?
    var sceneGeneration: Int
    var parameterEdits: [LiveParameterEdit]
    var timelineGeneration = 0
}

struct CanvasEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var live: CanvasPlate?
    @State private var outgoing: CanvasPlate?
    @State private var progress = 1.0
    @State private var fading = false
    @State private var fadeID = UUID()
    @State private var revealedSlot: UUID?
    /// The plate with a live frame on screen.
    @State private var readySlot: UUID?
    /// The plate whose live renderer has drawn.
    @State private var liveSlot: UUID?
    /// The plate that waits longer than usual: no live frame after `usualLoad`. Only then the spinner shows.
    @State private var slowSlot: UUID?
    @State private var armed = false

    /// A scene whose photos are in the media cache draws in about 40 ms. A scene with photos that were never
    /// decoded takes 300 to 600 ms. The spinner shows for a load slower than this.
    private let usualLoad = Duration.milliseconds(250)
    /// The crossfade. Short, so a switch feels direct; the blur hides the change of picture.
    private let fadeDuration = 0.3
    private let fadeBlur = 10.0

    var body: some View {
        CanvasStage(
            plates: canvasStack,
            progress: progress,
            fading: fading,
            reduceMotion: reduceMotion,
            blurAmount: fadeBlur,
            incomingSlot: live?.slot,
            onFirstFrame: reveal(slot:),
            onLive: { slot in
                liveSlot = slot
                model.editorIsLive()
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if isLoading {
                ProgressView()
                    .controlSize(.large)
                    .padding(18)
                    .background(.regularMaterial, in: .circle)
                    .transition(.opacity)
                    .accessibilityLabel("Loading scene")
            }
        }
        .animation(.easeOut(duration: 0.2), value: isLoading)
        .onAppear {
            stage(animated: false)
            armed = true
        }
        .onChange(of: model.sceneGeneration) { _, _ in
            stage(animated: armed)
        }
        .onChange(of: model.parameterEdits) { _, edits in
            live?.parameterEdits = edits
            live?.document = model.document
        }
        .onChange(of: model.timelineGeneration) { _, generation in
            live?.document = model.document
            live?.libraryScene = model.libraryScene
            live?.timelineGeneration = generation
        }
        .task(id: live?.slot) {
            guard let slot = live?.slot else { return }
            try? await Task.sleep(for: usualLoad)
            guard !Task.isCancelled else { return }
            // No live frame yet: the load is slower than usual.
            if liveSlot != slot { slowSlot = slot }
            // Safety net: a scene that never reports a frame still fades in.
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            reveal(slot: slot)
        }
    }

    private var isLoading: Bool {
        guard let slot = live?.slot, slowSlot == slot else { return false }
        return readySlot != slot || liveSlot != slot
    }

    private var canvasStack: [CanvasPlate] {
        var plates: [CanvasPlate] = []
        if let outgoing {
            plates.append(outgoing)
        }
        if let live {
            plates.append(live)
        }
        return plates
    }

    private func stage(animated: Bool) {
        let next = CanvasPlate(
            document: model.document,
            libraryScene: model.libraryScene,
            assetDirectory: model.assetDirectory,
            sceneGeneration: model.sceneGeneration,
            parameterEdits: model.parameterEdits,
            timelineGeneration: model.timelineGeneration
        )
        guard let current = live else {
            live = next
            progress = 1
            return
        }
        let sameScene = current.libraryScene?.id == next.libraryScene?.id
            && current.sceneGeneration == next.sceneGeneration
        if sameScene {
            live?.document = next.document
            live?.libraryScene = next.libraryScene
            live?.parameterEdits = next.parameterEdits
            return
        }
        if animated {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                // A plate that has not drawn yet is blank. Keep the plate on screen instead.
                let currentShows = readySlot == current.slot && progress > 0.02
                if outgoing == nil || currentShows {
                    outgoing = current
                }
                fadeID = UUID()
                progress = 0
                fading = false
                revealedSlot = nil
                live = next
            }
        } else {
            outgoing = nil
            progress = 1
            live = next
        }
    }

    private func reveal(slot: UUID?) {
        guard let slot, slot == live?.slot else { return }
        readySlot = slot
        guard outgoing != nil, revealedSlot != slot else { return }
        revealedSlot = slot
        let token = fadeID
        let duration = reduceMotion ? 0.01 : fadeDuration
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            fading = true
        }
        withAnimation(.smooth(duration: duration)) {
            progress = 1
        } completion: {
            guard token == fadeID else { return }
            outgoing = nil
            fading = false
        }
    }

}

private struct CanvasStage: View {
    var plates: [CanvasPlate]
    var progress: Double
    var fading: Bool
    var reduceMotion: Bool
    var blurAmount: Double
    var incomingSlot: UUID?
    var onFirstFrame: (UUID) -> Void
    var onLive: (UUID) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                // Each plate keeps its own scene's aspect in its own frame. Two scenes of different
                // shapes cross-fade; neither is stretched to the other's shape.
                ForEach(plates) { plate in
                    let incoming = plate.slot == incomingSlot
                    let size = CanvasFit.size(canvas: plateSize(plate), in: proxy.size)
                    FadingCanvas(
                        progress: progress,
                        incoming: incoming,
                        fading: fading,
                        amount: reduceMotion ? 0 : blurAmount,
                        plate: plate,
                        onFirstFrame: incoming ? { onFirstFrame(plate.slot) } : nil,
                        onLive: incoming ? { onLive(plate.slot) } : nil
                    )
                    .id(plate.slot)
                    .allowsHitTesting(false)
                    .frame(width: size.width, height: size.height)
                    .zIndex(incoming ? 1 : 0)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            // The app keeps this area, so a scene that opens next warms its renderer at the canvas size.
            .onChange(of: proxy.size, initial: true) { _, size in
                reportStage(size, scale: displayScale)
            }
            .onChange(of: displayScale) { _, scale in
                reportStage(proxy.size, scale: scale)
            }
        }
    }

    private func reportStage(_ size: CGSize, scale: CGFloat) {
        guard let plate = plates.first(where: { $0.slot == incomingSlot }) ?? plates.last else { return }
        model.stageChanged(area: size, scale: Double(scale), canvas: plateSize(plate))
    }

    private func plateSize(_ plate: CanvasPlate) -> CGSize {
        CGSize(width: plate.document.canvas.width, height: plate.document.canvas.height)
    }
}


struct ExportProgressSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export")
                .font(.headline)
            ProgressView(value: model.exportProgress)
            Text(model.exportDetail)
            Button("Cancel") { model.cancelExport() }
        }
        .padding(20)
        .frame(width: 360)
    }
}
