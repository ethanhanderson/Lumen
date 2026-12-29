# INVARIANTS

IDs are not reused: a rule that goes is deleted, and its ID stays retired.

## Scene files

## I-APP-SCN-1 — Every scene file is schema version 1 and validates against `Schemas/scene.v1.schema.json`
Participants: `Libraries/**/*.lumen.json`, `LumenComponents.SceneDocument`, `SceneStore`, `LumenEngine.SceneDocument.decode(json:)`, `scenelib`
Enforced by: runtime check (`SceneStore.load` and `save` reject other versions; engine `decode(json:)`); test (`SceneFormatTests.acceptRejectTable` row "schema 2", `scenelib` `libraryFilesRoundTrip`); the JSON Schemas serve editors, no validator (user decision, CAVEATS C5)

## I-APP-SCN-2 — Every library scene decodes with both the app type and the engine type
Participants: `LumenComponents.SceneDocument`, `LumenEngine.SceneDocument`, `EngineAdapter`
Enforced by: test (`SceneFormatTests.librariesDecodeWithBothTypes`, `SceneFormatTests.acceptRejectTable` pins where the two decoders differ, CAVEATS C3)

## I-APP-SCN-3 — Load then save keeps `meta`, `filters`, `timeline`, and `export.hide`. A UI edit to a store scene goes to the store, and the app never writes `Libraries/`
A UI edit is committed 0.4 s after the last edit, and at a scene switch, at Save, and at quit. Save As writes a copy to a file.
Participants: `SceneStore`, `SceneDocument`, `JSONValue`, `SceneDiff`, `AppModel` (`noteUserEdit(label:)`, `flushCommit()`, `prepareToQuit()`, `save()`, `saveAs()`), `LocalSceneService`
Enforced by: test for the file round trip (`SceneFormatTests.saveKeepsSceneData`, `SceneFormatTests.saveKeepsSubtitles`, `SceneDiffTests.diffOfAnEditReachesTheResult`); the commit path of the app (debounce, flush, quit) and "never into `Libraries/`": prose only (CAVEATS C4, C9). `SceneDiff` cannot express a `subtitles` change (CAVEATS C42).

## I-APP-SCN-4 — Ids and timeline targets
Library, category, and scene ids match `^[a-z0-9][a-z0-9-]*$`. A scene id equals its file stem and its asset folder name and is unique in its library. Node ids have no `.`. Each track target names an existing node or filter id. Keys are sorted by `t`.
Participants: `LibraryLoader.isValidID`, `LibraryLoader.load(folder:)`, `SceneValidator`, `SceneDatabase` (`commit`, `create`, import), scene files, `TimelineEvaluator` (engine)
Enforced by: runtime check (`LibraryLoader` reports a `LibraryIssue`; `SceneValidator` codes `invalidSceneID`, `invalidNodeID`, `duplicateNodeID`, `unresolvedTarget`, `unsortedKeys` on each store write; the store rejects a scene whose id is not its ref); test (`LibraryTests.idsAreValid`, `SceneValidatorTests.brokenRuleGivesItsCode`, `StoreWriteTests.aCommitOfAnotherScenesDocumentIsInvalid`); a scene file that no store write or import reads (a Save As file) is not checked (CAVEATS C10)

## I-APP-SCN-5 — Generated scenes are not edited by hand, and library files round-trip byte for byte
A file that `scenelib` writes round-trips through `JSONText`; a file that `lumen library.export` wrote after a store edit uses the store's canonical encoder and round-trips through the store (I-APP-DB-3, `ShippedLibrariesTests`). `libraryFilesRoundTrip` tells them apart by the `"key" : value` form of the canonical encoder.
The Examples library and the lower thirds come from the tables in `Tools/SceneLibrary/Sources/SceneLibraryKit/`. `scenelib` finds each library through `AppFolders.libraryFolder(id:)` (`Libraries/<folder>/<library id>`); the environment variable `LUMEN_LIBRARIES_ROOT` replaces the `Libraries` folder for a test copy. On 2026-12-03 the user removed the series callout, thumbnail, playlist cover and sermon video scenes with their generators.
The import marks these scenes `generated` (`GeneratedScenes.generators(inLibraryFolder:)`, `SceneOrigin.generated(by:)`). An edit to one returns the warning `generated scene: a generator will overwrite this edit`. The edit is not refused.
Participants: `scenelib`, `Libraries/`, `../LumenEngine/Tests/LumenEngineTests/Fixtures`, `GeneratedScenes`, `LocalSceneService`
Enforced by: test (`generatedScenesAreUpToDate`, `libraryFilesRoundTrip`, `writesPythonFloats`, `objectKeysKeepTheirPlace`; `GeneratedSceneTests.theShippedFoldersMapTheScenesThatScenelibBuilds_I_APP_SCN_5`, `GeneratedSceneTests.anEditOfAnImportedGeneratedSceneReturnsTheWarning_I_APP_SCN_5`); `scenelib check`

## I-APP-SCN-6 — The scene format is closed
Every node has an id that is unique in its scene, a `type` that is in the component catalog, and only props that the catalog has for that type or as common props. Every track target and `export.hide` id names a node. `SceneIssue.Code` lists the rules: `invalidSceneID`, `missingMetaKind`, `unknownType`, `unknownProp`, `wrongPropType`, `missingNodeID`, `invalidNodeID`, `duplicateNodeID`, `unresolvedTarget`, `duplicateTarget`, `unsortedKeys`, `nonFiniteNumber`, `unknownHideID`, `invalidAssetFolder`; `SceneEditor` adds `unknownNode`, `invalidIndex`, `invalidMove`. Checked on 2026-11-30 by a scan: all 192 library scenes (4788 nodes, 24 types) pass. The 21 prop names that the engine parameter list lacks (the common props such as `opacity`, `transform`, `mask`, `wipe`, and some Text and ImageTexture props) are in `EngineCatalog` (`commonProps`, `overrides`).
Participants: `ComponentCatalog`, `SceneValidator`, `SceneEditor.apply`, `SceneDatabase` (`commit`, `create`, import), `EngineCatalog` (`lumen`), `components.v1.json`
Enforced by: runtime check (`SceneValidator` before each store write; an import lists a failing file in `ImportReport.issues`); tests (`SceneValidatorTests.shippedSceneIsValid`, `SceneValidatorTests.brokenRuleGivesItsCode`, `StoreWriteTests.aCommitThatFailsValidationChangesNothingAndTheNextCommitHasTheNextRevision`, `ShippedLibrariesTests.theShippedLibrariesImportWithNoIssueAndNoConflict_I_APP_DB_3`); verifier (`lumen catalog check` in `scripts/verify.sh`: the shipped catalog equals the engine catalog)

## Scene edits and the store

## I-APP-EDIT-1 — An edit with a stale digest changes nothing
Participants: `SceneEdit.expectedDigest`, `SceneEditor.apply`, `SceneDatabase.commit` and `undo`, `EditError.conflict`, `StoreError.conflict`; for pages `PageDigest` (a page has no write that takes a digest: no frame moves, so the page digest is read only)
Enforced by: types (`EditError`, `StoreError`); tests (`SceneEditorTests.staleDigestThrowsConflict`, `SceneDatabaseTests.conflictChangesNothing_I_APP_EDIT_1`, `SceneDatabaseTests.undoWithAStaleDigestConflictsAndChangesNothing_I_APP_EDIT_1`, `LocalSceneServiceTests.staleDigestConflicts`, `LocalSceneServiceTests.storeConflictConflicts`, `StorePageTests.stalePageDigest`, `PageCommandTests.staleDigestIsAConflict`)

## I-APP-EDIT-2 — The inverse operations of an edit restore the scene
Participants: `SceneEditor.apply` (`EditOutcome.inverse`), `SceneDatabase.undo` and `revert`
Enforced by: tests (`SceneEditorTests.inverseRestoresDocument`, `SceneEditorTests.setMarkersWithoutTimeline`, `SceneEditorTests.removingTheLastTrack`, `SceneDatabaseTests.undoRestoresDocumentAsNewRevision`, `SceneDatabaseTests.revertMakesAnEarlierDocumentCurrentAsNewRevision`, `StoreWriteTests.undoAndRevertRefuseAHistoryThatDoesNotLeadToItsRecordedDigest`)

## I-APP-EDIT-3 — An edit applies whole, or not at all, and is one undo step
One edit is one revision. Undo is a revert to a revision, stored as a new revision (`SceneDatabase.undo`, `revert`). The Edit menu of the app registers one step for each edit (`AppModel.applyStored`) and runs `LocalSceneService.run(.undo)` with the revision before it.
Participants: `SceneEditor.apply`, `SceneDatabase.commit`, `undo`, `revert`, `AppModel+Store` (`StoreUndoStep`)
Enforced by: tests (`SceneEditorTests.failingBatchIsAllOrNothing`, `SceneDatabaseTests.commitAddsRevisionAndBumpsDigest`, `StoreWriteTests.aCommitThatFailsValidationChangesNothingAndTheNextCommitHasTheNextRevision`); the Edit-menu step of a UI edit: end-to-end test `FlowTests.testEditAndUndo` (`./scripts/e2e.sh`; it fails when the step is not registered); a UI edit while another waits: prose only (CAVEATS C41)

## I-APP-EDIT-4 — The store commit comes before the canvas; the canvas never holds a change that the store does not
One `EditGate` for each process orders commit, canvas and event for each scene. A page has its own turn (`LocalSceneService.pageGateKey`): the store change comes first, then `LiveCanvas.pageChanged`, then the event. A request that holds a scene turn takes the page turn inside it (scene turn, then page turn). The app's own edits, its moves of frames and its Edit menu undo use the same `SceneService` path as the agent tools.
Participants: `LocalSceneService` (`inPageTurns`, `announcePage`), `EditGate`, `LiveCanvas`, `AppCanvas` (`apply`, `pageChanged`), `AppModel.applyStored(_:ref:label:revision:)`, `PageModel` (`apply`, `frameChanged`), `SceneHost`
Enforced by: tests (`LocalSceneServiceTests.canvasGetsTheBaseDigest`, `LocalSceneServiceTests.persistedAndLiveWithCanvas`, `LocalSceneServiceTests.storeConflictConflicts`, `ControlReviewTests.concurrentEditsKeepOrder`, `ControlReviewTests.gateKeysByScene`, `PageCommandTests.arrangeOrder`, `PageCommandTests.rejectedDragChangesNothing`, `PageCommandTests.concurrentPageChangesKeepOrder`, `PageDecodingTests.moveAcrossPages`, `PageDecodingTests.moveInsideOnePage` (no hang)); the lock order is stated in `EditGate` and checked only by that no-hang test; the app side (`AppCanvas`, `applyStored`, `PageModel`, the UI commit): prose only (CAVEATS C4, C40)

## I-APP-DB-1 — Only `LumenStore` imports SwiftData, and only `Sendable` snapshots leave `SceneDatabase`
Participants: `SceneDatabase`, `LumenSchemaV4` (no record type is public), `StoreTypes.swift`
Enforced by: compiler (Swift 6 mode: a model object cannot cross the actor); verifier (`scripts/check-swift-structure.sh`, I-APP-STR-7)

## I-APP-DB-2 — One process writes the store at a time
The running app holds `writer.lock` (`flock`); the CLI talks to the app over the socket, and opens the store itself only when no app holds the lock. A second app instance opens the store as a reader (no socket, no commit, CAVEATS C39). A test copy of the app (another bundle id) has its own store and socket (`StoreLocation.resolve`).
Participants: `StoreLock`, `SceneDatabase.open(_:role:catalog:)`, `SceneHost`, `ServiceConnector`, `ControlServer`
Enforced by: runtime check (`StoreLock.acquire` throws `StoreError.locked`; a reader throws `StoreError.readOnly` on each write); tests in `LumenStoreTests` (`SceneDatabaseTests.secondWriterIsLockedWhileTheFirstIsHeld_I_APP_DB_2`, `readerRejectsWrites_I_APP_DB_2`, `closeReleasesTheWriterLockAndEndsTheDatabase_I_APP_DB_2`, `writeIsVisibleInSecondContainerOnSameFile_I_APP_DB_2`, `resolveDefaultAndOtherBundleIdAreSeparate_I_APP_RUN_3`) and `LumenControlTests` (`ControlServer ownership` suite: a second server on a live socket fails); "`ControlServer.run` runs only in the process that holds the lock": prose only

## I-APP-DB-3 — The store is the source of truth; `Libraries/` is its seed and its git form (approved by the user, 2026-11-30)
The store keeps the scenes. `Libraries/` seeds an empty store and holds the git form. Only `lumen library.export` and `scenelib` write `Libraries/`. An import never overwrites a store edit: a file that changed on both sides goes to the conflict list (`ImportReport.conflicts`). An import followed by an export writes no file. This replaces the old `CLAUDE.md` rule that the library JSON files are the source of truth. A `canvas.json` in a library folder is ignored by an import and never written by an export.
Participants: `SceneDatabase` (`importLibrary`, `exportLibrary`, `drift`), `SceneHost.open()` (seeds only a store with no library), `lumen` (`library.import`, `library.export`, `library.status`), `scenelib`, `LibraryCanvasManifest`, `CanvasFile.swift`
Enforced by: tests (`SceneDatabaseTests.importThenExportWritesNoFile_I_APP_DB_3`, `importNeverOverwritesAStoreEdit_I_APP_DB_3`, `importUpdatesAnUntouchedSceneWithARevisionThatUndoCanReverse_I_APP_DB_3`, `importDoesNotCreateADeletedSceneAgainAndListsAChangedFileAsAConflict_I_APP_DB_3`, `ShippedLibrariesTests.exportOfTheUneditedShippedLibrariesIsByteIdentical_I_APP_DB_3`, `ShippedLibrariesTests.theShippedLibrariesImportWithNoIssueAndNoConflict_I_APP_DB_3`, `StorePageTests.exportAndImportRoundTrip`, `StorePageTests.canvasConflict`, `StorePageTests.shippedLibraries`, `StoreCanvasRejectTests.rejectedPageKeepsTheFile`, `StoreCanvasRejectTests.notTakenFileIsNotDeleted`, `StoreCanvasRejectTests.canonicalExportKeepsTheFile`, `StoreCanvasRejectTests.readerExportKeepsTheFile`, `CanvasManifestTests`); "only two tools write `Libraries/`": prose only (`CLAUDE.md`); `lumen library.status` lists the drift but is not in `verify.sh`

## I-APP-DB-4 — A folder only groups design files: a scene address and a page key have two parts and do not name the folder (user decision, 2026-12-03)
A scene ref is `<library>/<scene>` and a page key is `<library>/<category>`. A library id is unique in the whole store. The folder of a library is the parent directory on disk (`Libraries/<folder id>/folder.json`, `Libraries/<folder id>/<library id>/library.json`) and `LibraryRecord.folderID` in the store; `library.json` has no folder field. A library directly under a root has no folder. `movePage` changes the library part of the address of a scene and keeps its history and its file bytes.
Participants: `FolderManifest`, `LibraryFolder`, `LibraryLoader.discover(in:)`, `SceneLibrary.folderID`, `FolderRecord`, `LibraryRecord.folderID`, `SceneDatabase` (`upsertFolder`, `deleteFolder`, `createLibrary`, `setFolder`, `movePage`, `deletePage`, `deleteLibrary`, `importFolder`, `exportFolder`, `importLibrary`), `SceneRef`, `PageKey`, `Schemas/folder.schema.json`
Enforced by: types (`SceneRef` and `PageKey` have two parts); tests (`FolderLoaderTests`, `FolderStoreTests`, `FolderFilesTests.importThenExportFolderAndLibraryWritesBytesIdenticalToTheFiles_I_APP_DB_3`, `MovePageTests`, `DeletePageTests`, `SchemaMigrationTests.aVersion3StoreOpensAsVersion4ReadsEverythingHasNoFolderAndTakesFolderWrites`, `LibraryHandlerTests`, `LibraryDecoderTests`); the layout of the shipped data: `LibraryTests.shippedLibrariesHaveNoErrors` (waits for the data move)

## I-APP-CTL-1 — The CLI and the MCP server run one command table
The table has 23 commands, and 15 of them are MCP tools. The five folder and library commands (`folder.set`, `folder.delete`, `folder.export`, `library.create`, `library.organize`) are CLI only, as `library.import`, `library.export` and `library.status` are.
Participants: `CommandTable`, `CLI`, `MCPServer`
Enforced by: structure (both read `CommandTable.all`); tests (`CommandTableTests.namesAreUnique`, `CommandTableTests.inputSchemasAreObjects`, the count of 23 commands and 15 tools in `CommandTableTests`, `PageCommandTests.tableHasThePageCommands`, `LibraryCommandTableTests.tableHasTheCommands`)

## I-APP-CTL-2 — An edit result states what is true: `persisted`, `live`, `undoable`
`persisted` is true only after the store commit returned. `live` and `undoable` come from `LiveCanvas.apply`; they are false with no canvas. A dry run stores nothing and touches no canvas.
Participants: `LocalSceneService`, `EditReport`, `LiveCanvas`
Enforced by: tests (`LocalSceneServiceTests.dryRunStoresNothing`, `persistedAndLiveWithCanvas`, `persistedWithoutCanvas`, `canvasOnAnotherScene`)

## Pages and frames

## I-APP-PAGE-1 — No frame covers another on a page
Participants: `PageLayout` (`automatic(_:aspect:)`, `overlaps`), `SceneDatabase.page` and `pages(in:)`
Enforced by: construction (`PageLayout.automatic` puts the frames in rows, and nothing else gives a frame a place); tests (`PageLayoutTests.automaticPlacesEveryFrameWithoutOverlap`, `PageLayoutTests.automaticIsInReadingOrder`, `StorePageTests.automaticPage`, `StorePageTests.mixedSizesPage`, `StorePageTests.shippedLibraries`)

## I-APP-PAGE-3 — The cached picture of a frame has its on-screen pixel size at the fitted scale (capped at native), and the frame cache stays within its budget
Participants: `FrameCachePolicy.plan`, `PageModel.cacheRequests`, `FrameCache` (`update`, `budget(for:)`), `FrameRenderPool`
Enforced by: tests for the plan (`FrameCachePolicyTests.focusedFrameGetsScreenSize`, `FrameCachePolicyTests.tightBudgetDropsOffScreenFirst`, `FrameCachePolicyTests.partialBudgetKeepsEarlierOffScreenFrames`, `FrameCachePolicyTests.orderGoesFromTheCentreOutward`); that `FrameCache` and `FrameRenderPool` follow the plan: prose only (the app has no test target, CAVEATS C4)

## I-APP-PAGE-4 — A STILL frame whose scene digest and texture size did not change is not rendered again; a page with no dynamic frame redraws only when something visible changed
A STILL frame is a frame whose scene is not dynamic (`SceneMotion.isDynamic` is false). The cache renders it once and keeps the picture. A page with no dynamic frame renders nothing after its fill and does not redraw until a frame, the selection or the view changes. The pictures of dynamic frames come from the motion loop (I-APP-PAGE-5) and cover the cached picture only while the motion runs.
Participants: `FrameCachePolicy` (`stale`, `evictable`), `FrameCache`, `PageModel.frameChanged`, `PageCanvasView`, `CanvasCompositor` (engine)
Enforced by: tests for the pure part (`FrameCachePolicyTests.staleMissing`, `staleOtherDigest`, `staleSmaller`, `staleCurrentOrLarger`, `oversizedIsStaleAndEvictable`, `evictableOutsideThePlan`); the cache, the redraw rule and "one edit gives one frame render": prose only (CAVEATS C4). `LUMEN_MOTION_LOG=1` prints each draw and each pool submit, so a page with no dynamic frame shows no line after its fill (CAVEATS C69).

## I-APP-PAGE-5 — Every frame of the shown page whose scene has a dynamic property plays its animation in the page view; under load all moving frames slow down together and none stops (user decision, 2026-12-03)
A scene is dynamic (`SceneMotion.isDynamic`) when a timeline track changes its value, an `auto-animate` prop moves, a `Text` has a `clock`, or a component reads the clock through a prop that is on (`FilmGrain.animated`, `TextTexture`, `Bloom.pulse`, `FilmStock.weave`, `WaveWarp.speed`, `Warp.flow.speed`, `Watercolor`, `AnalogSignal` with a time fault, `VHSTape`, `CRT.shutter` with a `shutterSpeed` that is not a whole number, each only with `fps` above 0; `Dither` never). `meta.kind` is not the rule. An `audio` track alone and `drivers` are not dynamic. The motion starts only after the first complete picture of the page is on screen, and it stops when a frame is focused, the page changes, the window is hidden, minimised or fully occluded, or Reduce Motion is on: the frames then show their still picture. All moving frames draw at ONE rate from `FrameMotionPolicy.rate` (30, 24, 20, 15, 12, 10, 8 or 6 frames per second, never 0).
Participants: `SceneMotion`, `FrameMotionPolicy` (`LumenComponents`), `SceneMotionIndex`, `PageModel.motionFrames`, `FrameMotion`, `MotionFrames`, `PageCanvasView` (`Coordinator`)
Enforced by: tests for the pure part (`SceneMotionTests`, including the shipped scenes: every scene of `ncbf-live` is dynamic, no scene of `ncbf-brand` or `ncbf-sermons` is, and in `examples` all but `gradient-maps` are; `FrameMotionPolicyTests`); the loop, the start and stop causes and the redraw: prose only (CAVEATS C4, C69)

## Interface

## I-APP-UI-1 — Liquid Glass is only on controls above the canvas, a glass shape never holds information together with a control, and no name shows two times in the window chrome (user decision, 2026-12-04)
The toolbar holds the names, the frame format and every frame action; its groups are the system glass. The canvas dock holds only what comes and goes with time: the fill progress (information), and the agent notice (information) with Undo as a glass button of its own. The playback bar has one glass shape for each purpose: transport, the scrubber, the time and the length, options. The chrome is the toolbar, the sidebar and the dock; the title area follows `WindowChrome`: the selected or open frame; else the design file when the sidebar is hidden; else nothing. The frame labels on the canvas are content, not chrome: the name of a selected frame shows in its label and in the title. No frame, label or other content has glass, and no glass sits on glass.
Participants: `ContentView` (the toolbar, `ExportMenu`, `ReadOnlyButton`), `AppModel.windowChrome(sidebarShown:)`, `CanvasDock`, `DockState`, `PlaybackBar`, `FrameLabels`
Enforced by: prose only (the app has no test target, CAVEATS C4). `glassEffect` appears only in `CanvasDock.swift` and `PlaybackBar.swift`.

## I-APP-UI-3 — The page canvas has a fixed view: it always shows every frame of the page fitted in the view; the user cannot pan or zoom it (user decision, 2026-12-03)
Participants: `PageModel.fittedViewport`, `PageCanvasView`, `CanvasDock`
Enforced by: code (`viewport` is read-only; only `PageModel.refit()` sets the fit, from `fittedViewport(of:viewSize:)`; `PageCanvasNSView` has no scroll, magnify or pan handler) and prose only (the app has no test target, CAVEATS C4). The focus transition is the one other change of the viewport: the app runs it, the user does not.

## I-APP-UI-4 — Frames cannot be moved: an automatic grid places every frame, and the grid follows the shape of the canvas area (user decision, 2026-12-03)
Participants: `PageModel.layout`, `PageLayout.automatic`, `PageCanvasView`, `CanvasDock`
Enforced by: code (no drag, nudge or arrange path exists: a press only selects, the dock has no move or tidy control, and `PageModel.laidOut` is the one function that places frames; the launch pre-render calls it too, so the pictures of a launch have the size that the window shows) and prose only (the app has no test target, CAVEATS C4). The package tests cover `PageLayout.automatic`.

## I-APP-UI-2 — The sidebar selection and the page control are derived from the shown page; a control that writes the value it already shows does not show the page again
Participants: `AppModel+Chrome` (`sidebarSelection`, `selectSidebar`, `choosePage`, `showDesignFilePage`), `PageControl`, `DesignSidebar`
Enforced by: prose only (CAVEATS C4).

## I-APP-UI-5 — The sidebar shows folders of design files; a folder only groups, and it is never a page target
A folder row opens or closes. It cannot be selected, and no page, frame or stored address names it. The design file rows inside it are the selectable rows. The folder that holds the selected design file opens when the selection moves into it.
Participants: `DesignSidebar` (`DesignFolderGroup`), `DesignIndex`, `AppModel+Chrome` (`refreshDesignIndex`, `sidebarSelection`), `LibraryStore.folders`
Enforced by: code (only `DesignFileLink` rows have a `SidebarItem` tag, and `SidebarItem` has no folder case) and prose only (the app has no test target, CAVEATS C4).

## I-APP-LOGO-1 — Every NCBF logo in a scene is live Text layers with the type settings of the Logo Package (user rule, 2026-12-03; scope set 2026-12-27)
Always set the logo with live Text layers, one for each run, never with an image of it. Each run uses Fraunces with opsz 144, SOFT 0, WONK 1 and the weight, italic and tracking in `Tools/SceneLibrary/Fixtures/logo/Specifications.txt`, and the runs of one logo keep their size ratio and spacing. `NCBFLogo.nodes` builds the layers. The scene is free to choose the rest: colour, size, place, alignment, opacity, effects, texture, motion and background. The rule is for the logo only: the church name or "NCBF" as ordinary text can use any style, and other pictures with "logo" in the name are fine.
Participants: `NCBFLogo` (`runs`, `nodes`, `issues`, `libraryIssues`, `renderCheck`), `scenelib` (`check`, `logo-check`), `Libraries/`
Enforced by: tests (`logoRunsAreTheSpecTable`, `logoIssuesFindWrongTextAndImages`, `logoIssuesLeaveOtherContentAlone`, `logoIssuesCheckBothRunsOfAWordmark`, `everyLibraryLogoFollowsTheSpec`, `logoNodesPlaceTheInk`); `scenelib check` (type settings of every library logo: a Fraunces Text whose whole text is a logo run, with the other run of a two-part logo in the same scene); `scenelib logo-check` (renders the five lockups and compares them with the reference pictures: ink box within 2 px and at most 0.4 % of the ink different away from the letter edges; about 1 minute; not in `verify.sh`). `logo-check` tests what `NCBFLogo.nodes` builds, not the library scenes. Prose only: the size ratio and spacing of the runs in a scene, and a logo set in another font family.

## Libraries

## I-APP-LIB-1 — One rule finds a scene's asset folder
A folder that holds `Fonts`, `Shapes`, or `Photos` is its own asset folder; else `<library>/<assets>/<assets.folder ?? scene id>`.
Participants: `LibraryLoader.assetDirectory(forSceneFile:sceneID:)`, `LibraryLoader.assetDirectory(forSceneFile:folderName:)`, `SceneAssets.folder`, `SceneDatabase` (`StoredScene.assetDirectory`), `AppModel`, `lumenctl` `LibraryFolder` (engine), `lumenexport`
Enforced by: tests (`ShippedLibrariesTests.aStoredSceneHasTheAssetFolderThatLibraryLoaderGives_I_APP_LIB_1`, `AssetFolderTests.aDuplicateHasTheAssetDirectoryOfItsSource_I_APP_LIB_1`, `DuplicateSceneTests.aDuplicateInTheSameLibraryHasTheAssetDirectoryOfItsSource_I_APP_LIB_1`); engine test (`testBareNamesResolveInTheSceneAssetFolder`); `lumenctl` and `lumenexport` do not apply the own-folder rule or `assets.folder` (CAVEATS C11, C36)

## I-APP-LINK-1 — A linked copy always shows its source: after every store write its document is `SceneLink.synced` of the source, and it takes no edit of its own
A linked copy is a scene with its own ref, page, order and history, and `SceneRecord.linkSource` names its source. The source is never itself a copy (one step, no chain, no cycle). Each write of a source document (`commit`, `undo`, `revert`, an import update) syncs its copies in the same save. A copy refuses `commit`, `undo` and `revert` (`StoreError.linkedCopy`); it can be moved in its library, moved with its page, deleted and unlinked. When the source goes (`delete`, `deletePage`), its copies become plain scenes with their last document; `movePage` points them at the new ref. A copy in another library uses the asset folder of its source (I-APP-LIB-1). The files keep the link in the `links` map of `category.json`, and a copy is also written as its full scene file. The app marks a copy on the canvas and refuses a UI edit of an open copy before the debounce.
Participants: `SceneLink` (`LumenEdit`), `SceneDatabase+Links.swift` (`createLink`, `unlink`, `copies(of:)`, `syncCopies`, `releaseCopies`, `retargetCopies`), `SceneDatabase` (`commit`, `undo`, `revert`, `delete`, `scene`), `movePage`, `deletePage`, `importLibrary`, `exportLibrary`, `CategoryManifest.links`, `SceneSummary.link`, `PageFrameInfo.link`, `CreateScene.Source.link`, `Organize.unlink`, `LinkHandlers.swift`, `AppModel+Links.swift`, `FrameLabels`
Enforced by: runtime check (`requireNotCopy` in each write of a copy; `createLink` refuses a copy as a source); tests (`LinkStoreTests`, `LinkExchangeTests`, `LinkCommandTests`, `SceneLinkTests`, `SchemaMigrationTests` version 4 to 5); the app side (the mark, the refused UI edit, the live update of a copy): prose only (CAVEATS C4)

## I-APP-LIB-2 — The shipped libraries load with no error issues, and every scene file is listed
A `category.json` lists each scene file under `Libraries/` once. `library.export` does not delete the file of a scene that the store no longer has, so such a file must be removed by hand. No test holds a count of the shipped scenes: the files give it.
Participants: `LibraryLoader.discover(in:)` (both depths: library and folder), `Libraries/`
Enforced by: `scripts/verify.sh`, which runs the tests `LibraryTests.shippedLibrariesHaveNoErrors` and `LibraryTests.everySceneFileIsLoadedOnce`. The app shows issues in the Problems section.

## Export

## I-APP-EXP-1 — Every video export hides the nodes in `export.video.hide`; the preview and the file keep them
Participants: `AppExport.hideEdits(_:)`, `AppModel.confirmExport`, `ExportCommand`, `lumenctl` (`sceneVideoHides`)
Enforced by: prose only (CAVEATS C4)

## I-APP-EXP-2 — An export can be cancelled
Participants: `AppModel.cancelExport()`, `LumenEngineExport.ExportCancellation`
Enforced by: test in LumenExport (`ExportTests.cancellingLeavesNoFile`); the app path is prose only (CAVEATS C4)

## I-APP-SUB-1 — Subtitle cues are in video time, and a video export writes them as an SRT sidecar cut to the video
Participants: `SubtitleTrack` (`clipped(to:)`, `srt()`), `SubtitleModel.transcribe` (audio time − trim start), `AppExport.writeSubtitleSidecar`, `ExportCommand`
Enforced by: tests in `LumenComponentsTests` ("I-APP-SUB-1: …" for clip and SRT round trip); the transcription offset and the sidecar call are prose only (CAVEATS C25)

## Runtime

## I-APP-RUN-1 — The main thread never calls `ShaderRenderer`
Participants: `FrameRenderPool`, `FrameCache`, `PageCanvasView`, `MetalCanvasView` (`CanvasRenderThread`), `SceneWarmup`, `AppSceneRenderer`
Enforced by: prose only; 3 escape hatches exist, 2 in the baseline wait for reasons (CAVEATS C1)

## I-APP-RUN-3 — A launch opens the store and reads the libraries, the stored view and its page off the main thread, and the first frame is on screen within the launch budget
`main()` starts `LaunchPipeline.begin()`, off the main thread, in parallel with the window. It opens the store (`SceneHost.open()`), reads all libraries from the store (`SceneHost.discover()`), reads the stored view (`PageModel.storedView()`) and the page snapshot (`SceneDatabase.page`), and starts the frame renders or the renderer of the focused scene. The mark `live frame` is the first frame picture on screen for a page view, and the first live frame for a focused view. Budget: 450 ms median from process start on a warm relaunch of a seeded store. The split view is in the first layout. The sidebar rows, the toolbar items and the dock are added after the first frame picture (`AppModel.chromeReady`). The first launch with an empty store imports the seed first, outside the budget (CAVEATS C38).
Participants: `LaunchPipeline`, `FramePrewarm`, `PageModel.storedView()`, `SceneHost`, `LibraryStore`, `AppModel.start()` and `chromeReady`, `DesignSidebar`, `ContentView`, `LaunchProfile`
Enforced by: verifier (`scripts/launch-time.sh`, run by hand: it opens the app window six times, so it is not in `verify.sh`; it uses its own `LUMEN_STORE`); code (`AppModel.start()` takes the launch read with `LibraryStore.applyLaunchRead()`; it waits for a read that is still running, it does not read; Reload Libraries uses `LibraryStore.reload() async`); `SceneDatabase.open` runs off the main thread: prose only (CAVEATS C43)

## I-APP-RUN-4 — The Mac has one registered copy of org.ncbf.Lumen: the Release build in ~/Applications, made from the current code
`scripts/install-app.sh` builds Release into a `.noindex` folder, quits a running Lumen, deletes the old `~/Applications/Lumen.app` (no file of an older build stays), copies the new bundle with `ditto`, checks its signature, removes every other Launch Services record of `org.ncbf.Lumen` (Xcode builds, old installs), registers the copy, deletes the build folder and opens Lumen again if it was running. Run it after each change to the app, the engine or the bundled libraries. Xcode DerivedData on this Mac ends in `.noindex`, so Spotlight lists only this copy (root CLAUDE.md, build folders).
Participants: `scripts/install-app.sh`
Enforced by: verifier (`scripts/install-app.sh` fails when the build has another bundle identifier, when the signature check fails, or when another record of `org.ncbf.Lumen` remains); running it after a change: prose only (root CLAUDE.md)

## I-APP-RUN-4 — One store owns every renderer that no canvas draws
`SceneWarmup` holds each renderer from the start of its load until a canvas claims it, and each parked renderer. A load needs no view, and its result reaches the render thread without a hop through the main thread. The frame pool (`FrameRenderPool`) keeps no renderer between fills: `releaseRenderers()` drops them, because one kept renderer costs 280 to 440 MB. The motion loop (`FrameMotion`) keeps one renderer for each dynamic frame of the shown page, and only for them: `stop()` drops them all when the motion stops (I-APP-PAGE-5). No stored picture stands in for a scene or a frame (user decision).
Participants: `SceneWarmup`, `WarmupRequest`, `WarmRenderer`, `FrameRenderPool`, `FrameMotion`, `FrameCache`, `PageCanvasView`, `MetalCanvasView.Coordinator`, `LaunchPipeline`, `AppModel.focusFrame`, `AppModel.openLibrary`
Enforced by: code (`MetalCanvasView` has no load queue and no renderer cache of its own; the pool calls `releaseRenderers()` when a fill ends); no test, the app target has none (CAVEATS C4, C31)

## I-APP-RUN-5 — The canvas shows the clock's time for the frame it presents; audio drift is corrected on the clock, never by jumping the audio
A video scene's render callback sets the renderer time to `PlaybackClock.time(atHost: update.targetPresentationTimestamp)` and draws with delta 0. Every 1 s the model compares the audio player with the clock and moves the clock anchor (`resync`) when they differ by more than 20 ms.
Participants: `PlaybackClock`, `PlaybackModel`, `MetalCanvasView` (`Coordinator.draw`), `EngineAdapter`
Enforced by: prose only. `PlaybackClock` has no test in the project (it needs `Synchronization`, so it cannot go into `LumenComponents`; the app has no test target, CAVEATS C4).

## End-to-end tests

## I-APP-E2E-1 — A UI test drives only the test copy (`org.ncbf.LumenTest`) with its own store and defaults, never the user's Lumen
`XCUIApplication.launch()` quits a running app with the same bundle identifier. `scripts/e2e.sh` builds the test copy with `LUMEN_APP_BUNDLE_ID=org.ncbf.LumenTest` into `/tmp/lumen-e2e.noindex`, stops when the built app has another bundle identifier, and at the end removes the copy, its Launch Services record and its defaults. Each launch gets a new store in the container of the test runner (`TestCopy.storeRoot`), never the user's store.
Participants: `LumenUITests/TestCopy.swift`, `scripts/e2e.sh`, the `LUMEN_APP_BUNDLE_ID` build setting of the target `Lumen`
Enforced by: verifier (`scripts/check-swift-structure.sh`: in `LumenUITests/`, an `XCUIApplication` initializer only as `XCUIApplication(url:)` in `TestCopy.swift`, and no string `"org.ncbf.Lumen"`); the bundle-identifier check in `scripts/e2e.sh`; `TestCopy.launch` starts only the app path that `scripts/e2e.sh` passes (`TEST_RUNNER_LUMEN_E2E_APP`)

## I-APP-E2E-2 — A flow finds a view by an identifier from `LumenComponents/AccessibilityIDs.swift` and judges its result with the oracle (`StoreOracle`), not from the accessibility tree alone
Participants: `Packages/LumenKit/Sources/LumenComponents/AccessibilityIDs.swift`, the app views that set the identifiers, `LumenUITests/`
Enforced by: the compiler (the app and the tests use the same constants); the oracle rule is prose only (CAVEATS C72)

## Structure

## I-APP-STR-1 — `LumenComponents` imports only Foundation
Enforced by: verifier (`scripts/check-swift-structure.sh`, on `Packages/LumenKit/Sources/LumenComponents`)

## I-APP-STR-2 — Library and category types live only in `LumenComponents`
Enforced by: verifier (`scripts/check-swift-structure.sh`: the app, `scenelib`, `LumenEdit`, `LumenStore`, `LumenControl` and `lumen` declare none)

## I-APP-STR-3 — Only `MetalCanvasView`, `StubRenderer`, `PageCanvasView`, `FrameRenderPool` and `FrameCache` create Metal pipelines or libraries in the app, and no shader source compiles at runtime
The app has no shader of its own.
Enforced by: verifier (`scripts/check-swift-structure.sh` allows `makeComputePipelineState`, `makeRenderPipelineState` and `makeLibrary(` only in those five files, and forbids `makeLibrary(source:)` everywhere)

## I-APP-STR-4 — No Python files in the project
Enforced by: verifier (`scripts/check-swift-structure.sh`)

## I-APP-STR-5 — Each folder in `Libraries/` is in the `opaque-folders` list of `project.xcproj`
Enforced by: verifier (`scripts/check-swift-structure.sh`)

## I-APP-STR-6 — Concurrency escape hatches carry an invariant ID
The 3 that exist today: 1 carries its ID (`WarmRenderer`), 2 are in `scripts/escape-hatch-baseline.txt` (`MetalCanvasView.Coordinator` and `CanvasRenderThread`).
Enforced by: verifier (`scripts/check-swift-structure.sh` fails on a new one; it scans the app, `Packages/LumenKit/Sources` and `Tools/SceneLibrary/Sources`)

## I-APP-STR-7 — Only `LumenStore` imports SwiftData, and `LumenControl` imports no SwiftData, Metal, `LumenEngine` or `MCP`
Participants: `Packages/LumenKit/Sources/LumenStore`, `Packages/LumenKit/Sources/LumenControl`
Enforced by: verifier (`scripts/check-swift-structure.sh`: `import SwiftData` outside `LumenStore`, and the four imports in `LumenControl`); the target graph of `Package.swift`
