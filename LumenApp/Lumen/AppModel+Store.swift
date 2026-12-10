import AppKit
import Foundation
import LumenComponents
import LumenControl
import LumenEdit
import LumenStore

/// What the store holds for the open library scene, and what waits to go there (I-APP-EDIT-4).
struct StoreBinding {
    var ref: SceneRef
    /// The document and digest of the stored scene.
    var document: SceneDocument
    var digest: SceneDigest
    /// The label of the edits that wait for a commit. nil: nothing waits.
    var label: String?
    /// The document that a commit in flight carries. nil: no commit runs.
    var inFlight: SceneDocument?
}

/// One commit of the app's own edit.
struct CommitJob {
    var ref: SceneRef
    var edit: SceneEdit
}

/// The edit of a scene that was left (a scene switch) while a commit of it was in flight.
struct OutgoingEdit {
    var ref: SceneRef
    var epoch: Int
    var document: SceneDocument
    var label: String
}

/// One step of the Edit menu. Its action makes the stored scene equal to revision `revertTo`; the step that this action
/// registers makes it equal to `opposite` again (redo).
struct StoreUndoStep {
    var ref: SceneRef
    var label: String
    var revertTo: Int
    var opposite: Int
    /// A redo step only: the revision that the undo run chose when it had stored a pending edit. nil: `revertTo`.
    var slot: RevisionSlot?

    /// The revision that this step's action makes the stored scene equal to.
    @MainActor var target: Int { slot?.value ?? revertTo }
}

/// A revision number that is set after the step that holds it was registered (see `AppModel.runStoreUndo`).
@MainActor
final class RevisionSlot {
    var value: Int

    init(_ value: Int) {
        self.value = value
    }
}

/// The scene store, seen from the model: the open scene is a store scene, the app's edits are committed to it through the one
/// `LocalSceneService` path (author `.user`), and the edits of agents arrive through `AppCanvas` (I-APP-EDIT-4).
extension AppModel {
    // MARK: Start

    /// Takes the store that `main()` opened, serves it, and listens to it. Call before the first scene opens.
    func startStore() {
        host = LaunchPipeline.host
        guard let host, host.canWrite, let service = host.start(canvas: AppCanvas(model: self, host: host)) else { return }
        self.service = service
        LumenSignals.setSocketPath(host.location.socketURL.path)
        let events = service.events()
        Task { [weak self] in
            for await event in events { await self?.storeEvent(event) }
        }
        AppQuit.prepare = { [weak self] in await self?.prepareToQuit() }
        AppQuit.unsaved = { [weak self] in self?.describeUnsaved() ?? "" }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            host.shutdown()
        }
    }

    /// Sends the edit that waits and ends. Before the app quits.
    func prepareToQuit() async {
        commitTask?.cancel()
        commitTask = nil
        await inFlightTask?.value
        commitTask?.cancel()
        commitTask = nil
        await commitPendingEdit()
    }

    /// What was not saved, as one line for the log of a quit that did not wait for the store.
    func describeUnsaved() -> String {
        guard let binding = storeBinding else { return "nothing waited" }
        return "scene \(binding.ref): edit \"\(binding.label ?? "none")\" waits, a commit is \(binding.inFlight == nil ? "not " : "")in flight"
    }

    /// The store address of the open scene; nil for a file, a template, or a read-only store.
    var openStoreRef: SceneRef? { storeBinding?.ref }

    // MARK: Binding

    /// Every open path calls this once the document and the library scene are set.
    func bindStore() {
        commitTask?.cancel()
        commitTask = nil
        bindingEpoch += 1
        guard service != nil, let scene = libraryScene, let digest = scene.digest else {
            storeBinding = nil
            return
        }
        storeBinding = StoreBinding(
            ref: SceneRef(library: scene.libraryID, scene: scene.sceneID), document: scene.document, digest: SceneDigest(value: digest))
    }

    // MARK: The app's own edits

    /// An edit of the open document happened (it is on the canvas already). The commit follows 0.4 s after the last edit.
    func noteUserEdit(label: String) {
        guard var binding = storeBinding else { return }
        // A linked copy takes no edit of its own (I-APP-LINK-1): the editor goes back to the stored document.
        if openSceneLink != nil {
            refuseEditOfLinkedCopy()
            return
        }
        binding.label = binding.label.map { $0 == label ? $0 : "Edit Scene" } ?? label
        storeBinding = binding
        scheduleCommit()
    }

    private func scheduleCommit() {
        commitTask?.cancel()
        commitTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await self?.commitPendingEdit()
        }
    }

    /// Starts the commit of the edit that waits, at once (a scene switch, Save). Returns before the store answers.
    /// - Ensures: no edit is dropped: when a commit is in flight, the edit that waits follows it, also after a scene switch.
    func flushCommit() {
        commitTask?.cancel()
        commitTask = nil
        guard let binding = storeBinding else { return }
        guard binding.inFlight != nil else {
            if let job = prepareCommit() { _ = launch(job) }
            return
        }
        guard let label = binding.label else { return }
        let outgoing = OutgoingEdit(ref: binding.ref, epoch: bindingEpoch, document: document, label: label)
        let wait = inFlightTask
        Task {
            await wait?.value
            await commitAfterInFlight(outgoing)
        }
    }

    /// The commit that follows a commit in flight. The scene is still open: the normal path. It is not: the captured document.
    private func commitAfterInFlight(_ outgoing: OutgoingEdit) async {
        if outgoing.epoch == bindingEpoch {
            commitTask?.cancel()
            commitTask = nil
            await commitPendingEdit()
        } else {
            await commitOutgoing(outgoing)
        }
    }

    /// Commits the edit of a scene that is not open any more: the difference between the store and the captured document.
    private func commitOutgoing(_ outgoing: OutgoingEdit) async {
        guard let host, let service, let stored = try? await host.libraryScene(outgoing.ref) else { return }
        guard let ops = SceneDiff.ops(from: stored.document, to: outgoing.document), ops.count <= SceneEdit.maxOps else {
            errorMessage = "The last change to a scene that you left was not saved: it is too large to send as one edit."
            return
        }
        guard !ops.isEmpty else { return }
        let edit = SceneEdit(label: outgoing.label, expectedDigest: SceneDigest.of(stored.document), ops: ops)
        let response = await service.run(.editScene(ref: outgoing.ref, edit: edit, dryRun: false), author: .user)
        if case .failure(let failure) = response {
            NSLog("Lumen: the store refused the edit of %@ (%@): %@", "\(outgoing.ref)", failure.code.rawValue, failure.message)
            errorMessage = Self.notSaved(failure.message)
        }
    }

    func commitPendingEdit() async {
        commitTask = nil
        guard let job = prepareCommit() else { return }
        await launch(job).value
    }

    /// Runs one commit as a task that others can wait for (`inFlightTask`).
    private func launch(_ job: CommitJob) -> Task<Void, Never> {
        let task = Task { await send(job) }
        inFlightTask = task
        return task
    }

    /// The edit that waits, as one store edit: `SceneDiff` from the stored document to the open one. Marks it in flight.
    /// - Ensures: nil when nothing waits, a commit is in flight (the next commit follows it), or the edit is empty.
    /// - Ensures: an edit that no operation list can express (a changed node tree, more than `SceneEdit.maxOps` operations)
    ///   sets `errorMessage` and reads the scene from the store again; the edit is lost.
    private func prepareCommit() -> CommitJob? {
        guard var binding = storeBinding, let label = binding.label, binding.inFlight == nil else { return nil }
        guard let ops = SceneDiff.ops(from: binding.document, to: document), ops.count <= SceneEdit.maxOps else {
            NSLog("Lumen: the edit of %@ cannot be sent to the store as operations. The scene is read from the store again.", "\(binding.ref)")
            errorMessage = "The change was not saved: it is too large to send to the scene store as one edit."
            storeBinding?.label = nil
            let ref = binding.ref
            Task { await reloadFromStore(ref) }
            return nil
        }
        binding.label = nil
        if !ops.isEmpty { binding.inFlight = document }
        storeBinding = binding
        guard !ops.isEmpty else { return nil }
        return CommitJob(ref: binding.ref, edit: SceneEdit(label: label, expectedDigest: binding.digest, ops: ops))
    }

    private func send(_ job: CommitJob) async {
        guard let service else { return }
        let response = await service.run(.editScene(ref: job.ref, edit: job.edit, dryRun: false), author: .user)
        finishCommit(job, response)
    }

    private func finishCommit(_ job: CommitJob, _ response: ControlResponse) {
        guard storeBinding?.ref == job.ref else { return }
        storeBinding?.inFlight = nil
        inFlightTask = nil
        if case .edit = response {
            // The stored document and digest were taken in `applyStored`, during the call.
            if storeBinding?.label != nil { scheduleCommit() }
            return
        }
        if case .failure(let failure) = response {
            NSLog("Lumen: the store refused the edit of %@ (%@): %@ The scene is read from the store again.", "\(job.ref)", failure.code.rawValue, failure.message)
            errorMessage = Self.notSaved(failure.message)
        }
        Task { await reloadFromStore(job.ref) }
    }

    /// The one sentence for a change that the store did not take.
    private static func notSaved(_ reason: String) -> String {
        let first = reason.split(separator: ".", maxSplits: 1).first.map(String.init) ?? reason
        return "The change was not saved: \(first.trimmingCharacters(in: .whitespacesAndNewlines))."
    }

    /// The open scene shows what the store holds. The edits that waited are lost.
    func reloadFromStore(_ ref: SceneRef) async {
        guard let host else { return }
        do {
            let stored = try await host.libraryScene(ref)
            if let known = libraries.scene(ref: ref) {
                libraries.replace(known.updated(document: stored.document, encoded: stored.encoded, digest: stored.digest))
                pageModel?.frameChanged(ref, digest: stored.digest.map { SceneDigest(value: $0) } ?? SceneDigest.of(stored.document))
            }
            guard storeBinding?.ref == ref, let digest = stored.digest else { return }
            storeBinding?.inFlight = nil
            undoTokens.removeAllSteps(from: undoManager)
            topStoreStep = nil
            take(stored.document, encoded: stored.encoded, digest: SceneDigest(value: digest))
        } catch {
            NSLog("Lumen: the scene %@ cannot be read from the store: %@", "\(ref)", "\(error)")
        }
    }

    /// The open scene takes a stored document: the canvas shows it at the current time, the edits that wait are dropped.
    /// - Ensures: `parameterEdits` is empty (an old value is never applied over the new document); a changed `audio`,
    ///   `subtitles` or `canvas.durationSeconds` loads playback and subtitles again at the current time.
    private func take(_ stored: SceneDocument, encoded: Data, digest: SceneDigest) {
        commitTask?.cancel()
        commitTask = nil
        let previous = document
        if let open = libraryScene { libraryScene = open.updated(document: stored, encoded: encoded, digest: digest.value) }
        document = stored
        parameterEdits = []
        storeBinding?.document = stored
        storeBinding?.digest = digest
        storeBinding?.label = nil
        bumpTimelineGeneration()
        reloadMediaIfChanged(from: previous, to: stored)
    }

    private func reloadMediaIfChanged(from old: SceneDocument, to new: SceneDocument) {
        guard old.audio != new.audio || old.subtitles != new.subtitles || old.canvas.durationSeconds != new.canvas.durationSeconds else { return }
        let time = playback.currentTime
        playback.load(document: new, assetDirectory: assetDirectory)
        subtitles.load(document: new, assetDirectory: assetDirectory)
        playback.seek(to: time)
        applyCanvasDurationToExport()
    }

    // MARK: Changes that the store made

    /// `LiveCanvas.apply`. The store holds `outcome` already.
    /// - Parameter revision: the store revision that this change created (nil when it could not be read: no undo step).
    /// - Ensures: the libraries show it. When `ref` is a frame of the shown page: only that frame renders again
    ///   (`PageModel.frameChanged`), and one undo step is registered. When `ref` is also the scene in the live editor: the model holds its
    ///   document and digest, and the editor shows it without a restart (unless it is the model's own commit).
    ///   Returns false when `ref` is neither a frame of the shown page nor the open scene.
    func applyStored(_ outcome: EditOutcome, ref: SceneRef, label: String, revision: Int?) -> Bool {
        guard let encoded = try? SceneCanonical.data(outcome.document) else { return false }
        if let revision {
            storedEdits[ref] = StoredEdit(revision: revision, label: label)
            noteNewestRevision(ref, revision)
        }
        refreshLibraries(outcome, encoded: encoded, ref: ref)
        let isShownFrame = pageModel?.frame(for: ref) != nil
        let isOpen = showsEditor && storeBinding?.ref == ref
        guard isShownFrame || isOpen else { return false }
        if isShownFrame { pageModel?.frameChanged(ref, digest: outcome.digest) }
        if isOpen, let binding = storeBinding {
            if isOwnCommit(outcome, binding) {
                storeBinding?.document = outcome.document
                storeBinding?.digest = outcome.digest
                if let open = libraryScene { libraryScene = open.updated(document: outcome.document, encoded: encoded, digest: outcome.digest.value) }
            } else {
                adoptForeign(outcome, encoded: encoded, binding: binding)
            }
        }
        if let revision, revision >= 1 {
            registerStoreUndo(StoreUndoStep(ref: ref, label: label, revertTo: revision - 1, opposite: revision))
        }
        return true
    }

    private func refreshLibraries(_ outcome: EditOutcome, encoded: Data, ref: SceneRef) {
        guard let known = libraries.scene(ref: ref) else { return }
        libraries.replace(known.updated(document: outcome.document, encoded: encoded, digest: outcome.digest.value))
        SceneWarmup.shared.discard(key: "library:\(known.id)")
    }

    /// The open scene takes a change of another writer. The edits of the user that were not saved yet go on top of it.
    /// - Ensures: when the two cannot be joined, the stored document stays and `errorMessage` says so.
    private func adoptForeign(_ outcome: EditOutcome, encoded: Data, binding: StoreBinding) {
        let pending = SceneDiff.ops(from: binding.document, to: document)
        if binding.label != nil || binding.inFlight != nil {
            NSLog("Lumen: a change of %@ by another writer arrived while edits were not saved yet.", "\(binding.ref)")
        }
        let label = binding.label ?? "Edit Scene"
        take(outcome.document, encoded: encoded, digest: outcome.digest)
        guard pending?.isEmpty != true else { return }
        guard let pending, let catalog = host?.catalog,
              let joined = try? SceneEditor.apply(SceneEdit(label: label, expectedDigest: nil, ops: pending), to: outcome.document, catalog: catalog) else {
            errorMessage = "A change by another writer replaced your last edit, because the two changes do not fit together."
            return
        }
        document = joined.document
        bumpTimelineGeneration()
        noteUserEdit(label: label)
    }

    /// True when `outcome` is the commit that this model has in flight: its document equals the one that was sent.
    private func isOwnCommit(_ outcome: EditOutcome, _ binding: StoreBinding) -> Bool {
        guard let sent = binding.inFlight else { return false }
        return SceneDiff.ops(from: outcome.document, to: sent)?.isEmpty == true
    }

    /// `LiveCanvas.closed`: the store deleted `ref`.
    /// - Ensures: a canvas that shows `ref` focused shows its page again; the libraries no longer hold the scene.
    func storeClosed(_ ref: SceneRef) {
        removeScene(ref)
        pageModel?.sourcesChanged()
        guard pageModel?.focusedSceneID == ref.scene || (showsEditor && storeBinding?.ref == ref) else { return }
        if storeBinding?.ref == ref { storeBinding = nil }
        showsEditor = false
        focusLiveReady = false
        pageModel?.isCovered = false
        pageModel?.leaveFocus()
        pageModel?.select(nil)
        if pageModel == nil { newCanvas(.blank) }
    }

    private func removeScene(_ ref: SceneRef) {
        forgetUndoSteps(of: ref)
        guard let known = libraries.scene(ref: ref) else { return }
        libraries.remove(id: known.id)
        SceneWarmup.shared.discard(key: "library:\(known.id)")
    }

    /// `LiveCanvas.capture`: the document and asset folder of the focused scene, or nil when `ref` is not focused.
    func captureState(for ref: SceneRef) -> (document: SceneDocument, assetDirectory: URL?)? {
        guard showsEditor, storeBinding?.ref == ref else { return nil }
        return (document, assetDirectory)
    }

    /// Keeps the libraries true for scenes that an agent created, moved, changed or deleted while the app runs.
    func storeEvent(_ event: ControlEvent) async {
        switch event {
        case .sceneCreated(let summary):
            _ = await mirror(summary)
        case .sceneChanged(let ref, _, let revision, let author):
            noteStoredChange(ref, revision: revision)
            await storeSceneChanged(ref)
            if author == .agent { noteAgentEdit(ref, revision: revision) }
        case .sceneDeleted(let ref):
            removeScene(ref)
            pageModel?.sourcesChanged()
        case .librariesChanged:
            // `LiveCanvas.librariesChanged` (`AppCanvas`) already read the libraries again before the service sent this event.
            break
        case .sceneOpened, .pageChanged:
            break
        }
    }

    /// A scene that is not open: the libraries and the preview take the stored scene. The open scene: its document came
    /// through `applyStored`; only a move to another category is taken here.
    private func storeSceneChanged(_ ref: SceneRef) async {
        guard let summary = try? await host?.summary(ref) else { return }
        guard storeBinding?.ref == ref else {
            // A synced linked copy reaches the app only here (I-APP-LINK-1): a shown frame draws by scene digest, and a kept
            // renderer of the old document must not come back when the scene opens.
            if let scene = await mirror(summary) { SceneWarmup.shared.discard(key: "library:\(scene.id)") }
            pageModel?.frameChanged(ref, digest: summary.digest)
            return
        }
        // The open scene is a linked copy whose source changed (I-APP-LINK-1): it takes the stored document, with no undo step.
        if summary.link != nil, storeBinding?.digest != summary.digest {
            // The scene may be bound but off screen (its frame left the focus), with a kept renderer of the old document.
            if let known = libraries.scene(ref: ref) { SceneWarmup.shared.discard(key: "library:\(known.id)") }
            await reloadFromStore(ref)
            return
        }
        guard let known = libraries.scene(ref: ref), known.categoryID != summary.categoryID, let moved = await mirror(summary) else { return }
        guard let open = libraryScene, storeBinding?.ref == ref else { return }
        let place = LibraryScene(
            id: moved.id, libraryID: moved.libraryID, categoryID: moved.categoryID, sceneID: moved.sceneID, fileURL: nil,
            assetDirectory: moved.assetDirectory, document: open.document, encoded: open.encoded, digest: open.digest)
        libraryScene = place
    }

    /// Reads the scene from the store into the libraries at its place. Returns the scene.
    private func mirror(_ summary: SceneSummary) async -> LibraryScene? {
        guard let scene = try? await host?.libraryScene(summary.ref) else { return nil }
        libraries.insert(scene, at: summary.order)
        pageModel?.sourcesChanged()
        return scene
    }

    // MARK: Undo

    private func registerStoreUndo(_ step: StoreUndoStep) {
        guard undoRuns == 0, let undoManager else { return }
        addUndoStep(step, to: undoManager)
    }

    /// One step: its action makes the stored scene equal to revision `revertTo` (`SceneService.run(.undo)` with `revision`).
    /// The step that the action registers goes the other way, so redo reverses the undo.
    private func addUndoStep(_ step: StoreUndoStep, to undoManager: UndoManager) {
        // A store edit does not come from a user event. The window's undo manager groups by event, and with
        // no event its group stays open, so two edits became one undo step (seen 2026-11-30 in a test copy).
        // Outside an undo or redo, each step gets a group of its own.
        let ownGroup = !undoManager.isUndoing && !undoManager.isRedoing
        let groupedByEvent = undoManager.groupsByEvent
        // An undo puts this step on the redo stack: the undo stack then has a top that is not known. Any other registration puts it on top.
        topStoreStep = undoManager.isUndoing ? nil : StoredEditKey(ref: step.ref, revision: step.opposite)
        if ownGroup {
            while undoManager.groupingLevel > 0 { undoManager.endUndoGrouping() }
            undoManager.groupsByEvent = false
            undoManager.beginUndoGrouping()
        }
        undoManager.registerUndo(withTarget: undoTokens.token(for: step.ref)) { [weak self] _ in
            self?.undoStoreEdit(step)
        }
        undoManager.setActionName(step.label)
        if ownGroup {
            undoManager.endUndoGrouping()
            undoManager.groupsByEvent = groupedByEvent
        }
    }

    private func undoStoreEdit(_ step: StoreUndoStep) {
        // The Undo button of the notice reversed this edit already: this step does nothing.
        if noticeUndone.remove(StoredEditKey(ref: step.ref, revision: step.opposite)) != nil { return }
        guard let undoManager, service != nil else {
            undoTokens.removeAllSteps(from: self.undoManager)
            topStoreStep = nil
            return
        }
        // The undo manager is undoing now, so this step is the redo of the one that runs. Its target is set by the run (`runStoreUndo`).
        let slot = RevisionSlot(step.opposite)
        addUndoStep(StoreUndoStep(ref: step.ref, label: step.label, revertTo: step.opposite, opposite: step.target, slot: slot), to: undoManager)
        // One run at a time: the next run waits and reads the digest that this one leaves.
        let previous = undoChain
        undoChain = Task {
            await previous?.value
            await runStoreUndo(step, redoSlot: slot)
        }
    }

    /// Makes the stored scene equal to revision `step.target` (`SceneService.run(.undo)`).
    /// - Ensures: `undoRuns` is raised from the first line, before a pending edit of the editor is committed. That commit is then no
    ///   step of its own and does not clear Redo.
    /// - Ensures: Command-Z with a pending edit commits it, then reverts the step that was on top (which reverses the pending edit
    ///   too): one press. The step that Redo runs restores BOTH: `redoSlot` becomes the newest revision after that commit.
    func runStoreUndo(_ step: StoreUndoStep, redoSlot: RevisionSlot? = nil) async {
        undoRuns += 1
        defer { undoRuns -= 1 }
        guard let service, let digest = await undoBaseDigest(step.ref) else { return }
        if let redoSlot, let newest = newestRevisions[step.ref] { redoSlot.value = newest }
        let response = await service.run(.undo(ref: step.ref, expectedDigest: digest, revision: step.target), author: .user)
        guard case .failure(let failure) = response else { return }
        NSLog("Lumen: the undo of %@ failed (%@): %@", "\(step.ref)", failure.code.rawValue, failure.message)
        errorMessage = "The undo failed: the scene in the store changed. The scene was read again."
        undoTokens.removeAllSteps(from: undoManager)
        topStoreStep = nil
        await reloadFromStore(step.ref)
    }

    /// The digest that an undo of `ref` expects. The scene in the editor commits its waiting edit first (it has an undo step of
    /// its own) and uses the digest that the model holds; any other frame uses the digest that the store holds now.
    private func undoBaseDigest(_ ref: SceneRef) async -> SceneDigest? {
        guard storeBinding?.ref == ref else { return try? await host?.summary(ref).digest }
        await inFlightTask?.value
        commitTask?.cancel()
        commitTask = nil
        await commitPendingEdit()
        await inFlightTask?.value
        guard let binding = storeBinding, binding.ref == ref else { return try? await host?.summary(ref).digest }
        return binding.digest
    }
}

extension LibraryScene {
    /// The same scene (id, category, asset folder) with a new document, new bytes and a new digest.
    func updated(document: SceneDocument, encoded: Data, digest: String?) -> LibraryScene {
        LibraryScene(
            id: id, libraryID: libraryID, categoryID: categoryID, sceneID: sceneID, fileURL: fileURL,
            assetDirectory: assetDirectory, document: document, encoded: encoded, digest: digest)
    }
}
