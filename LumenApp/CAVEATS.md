# CAVEATS

Open gaps only. Delete an entry when its gap closes. IDs are not reused.

## Language mode and checks

- C1 — The app and `LumenComponents` use the Swift 5 language mode with default isolation `nonisolated`; the other
  `LumenKit` targets use Swift 6. 3 escape hatches (1 with an invariant ID, 2 in `scripts/escape-hatch-baseline.txt`) and
  the render thread in `MetalCanvasView` need an isolation design first. Proposal: migrate `LumenComponents`, then the app.
- C13 — Warnings as errors (`SWIFT_TREAT_WARNINGS_AS_ERRORS`) is not set in the app project. It comes with C1.
- C12 — Old functions above McCabe 10: 5, in `.swiftlint-baseline.json` (app 1, `LumenComponents` 1, `scenelib` 3).
- C43 — `SceneDatabase.open` does file work and must not run on the main thread. The rule is prose only; a
  `dispatchPrecondition` is the intended guard.

## Tests

- C4 — The UI test target `LumenUITests` covers three flows (`E2EFlow`): launch, page and focus, edit and undo. Nothing tests `AppExport` (I-APP-EXP-1), the app side of linked copies (`AppModel+Links`, the frame mark, I-APP-LINK-1), export cancel from the app,
  `SceneHost`, `AppCanvas`, the rest of `AppModel+Store` (a UI edit that meets an agent edit, C40 to C42), `SceneWarmup`, `PlaybackClock`, `PlaybackBar`,
  playback sync and drift correction, or the page canvas (`PageModel`, `PageCanvasView`, `FrameCache`, `FrameRenderPool`,
  `FramePrewarm`). The pure parts of the page canvas are tested in the package (`FrameCachePolicy`, `PageLayout`,
  `CanvasViewport`). `PlaybackClock` can move to the package only if `LumenComponents` may import `Synchronization`
  (I-APP-STR-1).
- C72 — The rule that a flow checks its result with `StoreOracle` (I-APP-E2E-2) is prose only.
- C73 — An export flow would write to `~/Pictures/Lumen` and `~/Movies/Lumen` (`AppPaths`):
  the test copy has no export folder of its own yet.
- C74 — `TimelinePanel` makes one accessibility element for every key of every shown track (`KeyAccessibilityLayer`), not
  only the keys in view: a scene with many keys rebuilds all of them when the selection changes.
- C5 — `Schemas/*.json` serve editors; no test validates against them (user decision: decoder parity tests instead).
  A schema edit must match `SceneFormatTests`.
- C35 — `./scripts/pixel-check.sh` fails today: its baseline (`scripts/baseline/`) predates the current `ncbf-live`
  scenes and has no record mode. It leaves out `examples/effects/illusion-envelope` (engine C-PERF), and it renders the
  scenes that set `assets.folder` without their photos and fonts (C36). It is not in `verify.sh`.
- C61 — `ShippedLibrariesTests.timings` takes about 22 ms for the shipped scenes (budget 20 ms) and can fail its 25 ms
  guard in a full parallel run.

## Scene format and model

- C3 — Two `SceneDocument` types decode the same files with different rules: the app type requires `id`, `canvas` and a
  non-empty root `type`; the engine type rejects an unknown `ease` or `wave.shape`. The app saves with sorted keys and
  integral numbers as integers; `scenelib` keeps the key order and writes `1.0`. `EngineAdapter` converts by JSON.
  `SceneFormatTests.acceptRejectTable` pins the differences. Proposal: one shared decoder.
- C6 — `SceneParameters` and `LiveParameterEdit` are model code in the app target, not in `LumenComponents`.
- C10 — `SceneValidator` runs on each store write and import. A Save As file is not checked.
- C19 — Save and Save As write the audio path absolute (`document.audio.file`), so a saved scene does not move to
  another machine.
- C23 — Track labels come from a word table in `LumenComponents/TrackLabels.swift`; a prop word that is not in it gets a
  camelCase-split label. The engine's `ShaderParameters.json` has a `detail` text for each prop but no public API for it.
- C70 — `SceneMotion.isDynamic` copies the clock rules of the engine by hand (`FilmGrain.animated`, `TextTexture`
  `animated` and `fps`, `Bloom.pulse`, `FilmStock.weave`, `WaveWarp.speed`, `Warp.flow.speed`, `Watercolor`,
  `AnalogSignal`, `VHSTape`, `CRT.shutter`, `auto-animate`). A new engine component that reads the clock is a still frame in the page view until the table changes.
  The `SimulationHistory.catalog` components are not dynamic by this rule. Proposal: clock data in the engine catalog.

## Libraries, store and tools

- C9 — `AppPaths` reads the bundle copy of `Libraries/` first, then the source folder through `#filePath`. Nothing stops
  Save As into the source `Libraries/`.
- C11 — `lumenctl`'s `LibraryFolder` does not use a folder that holds its own `Fonts`, `Shapes` or `Photos`.
- C15 — The `scenelib` package depends on `LumenEngine`, but no file imports it; it uses only `LumenEngineExport`.
- C36 — `lumenctl` and `lumenexport` do not read `assets.folder`; a scene that sets it needs `--assets <folder>`.
- C38 — The first launch with an empty store waits on the main thread for the seed import (about 1 to 2 s,
  `LaunchPipeline.takeLaunchLibraries()`).
- C39 — A reader app (another instance holds the writer lock, I-APP-DB-2) has no service: a UI edit commits nothing, no
  `control.sock` is served, and it gets no library events.
- C40 — A UI edit that waits for its commit and meets an agent edit of the same scene is joined with `SceneDiff.ops`
  (`AppModel.adoptForeign`). If that fails, or the store refuses the commit, the UI edit is lost and `errorMessage` says so.
- C42 — `SceneDiff.ops` cannot express a `subtitles` change, a change of node-tree shape, or more than 128 operations;
  such a UI edit is lost (C40).
- C44 — A store file that a build wrote before `LumenSchemaV1` was final does not open; delete it.
- C45 — A writer deletes SwiftData change history older than 7 days when it opens the store; a reader with an older
  token reloads everything. The scene revisions that undo uses are never pruned.
- C47 — `AppPaths.ensureDirectories()` deletes the old `Previews` and `ScenePreviews` folders at each launch. Remove that
  code once no machine has them.
- C66 — A page that moves to another library moves no asset file: move the asset folders by hand. `movePage` and
  `deletePage` take page turns but no scene turns, so a scene edit at the same moment can fail with `notFound`.
- C68 — Folders of design files: (1) an existing store keeps the old asset place of a library that moved inside the seed
  folder until `lumen library.import` of the new directory; (2) `library.organize --action setFolder` without a folder
  does not survive the next import below a `folder.json`; (3) a library or folder without `order` shows
  `9.223372036854776e+18` in JSON output; (4) `follow` changes the asset place also when the import ends in a
  `library.json` conflict; (5) with two pages of the same category id, the app shows the first page of the store, and a
  stored page key for such a page is not mapped.
- C75 — Linked copies (I-APP-LINK-1): (1) a copy that an import syncs in ANOTHER library gets no `.sceneChanged` event, so
  the running app shows it after the next read of its page; (2) a `links` entry whose source library is not in the store
  waits, and the copy keeps the document of its file until that library is imported; (3) a copy in another library has no
  asset folder of its own, so a tool that reads only the files of that library (not the store) finds no assets for it;
  (4) the app refuses a UI edit of an open copy after the inspector changed the document: the editor goes back to the
  stored document, but the inspector controls are not disabled.

## Interface and playback

- C2 — The export sheet does not use the LumenExport loop check (`.loop` range).
- C17 — The first play of an audio file with no cached analysis drops about one frame in the first 0.15 s. While the
  clock is paused, the display link keeps firing at the scene rate.
- C18 — A renderer that holds an uncommitted timeline edit is not parked in `SceneWarmup`.
- C20 — A paused video scene keeps drawing for 2 s after a change (`pausedSettleSeconds`), because the engine has no flag
  for media that a better version will replace. Proposal: that engine flag.
- C25 — Subtitles: a transcript uses the audio trim at the time of transcription (I-APP-SUB-1); a new trim needs a new
  transcript. All scenes with one id share `AppPaths.subtitlesDirectory/<scene id>.srt`. `SubtitleTranscriber` feeds the
  whole trimmed audio into an unbounded `AsyncStream`. `SubtitleTrack.cue(at:)` looks back at most 32 cues.
- C26 — SwiftUI `Menu` has no open-state API, so the playback bar can fade while the Subtitles or Speed menu is open.
- C31 — `SceneWarmup.park` does not serve a claim that waits for the same scene, so that scene loads twice.
- C37 — The Edit menu shows "Undo" without the edit label (cause not found).
- C41 — Cmd-Z while a UI edit waits commits that edit first, so one Cmd-Z undoes both.
- C50 — Overview frames render at reduced size and differ slightly from a downscale of the native picture (mean 3 to 5
  of 255); `page.render` follows the same rule. Timed and video frames show a still at the default time.
- C51 — A scene opened from a file opens focused with no page, and Back leaves it without a prompt.
- C57 — The Undo button of the agent notice leaves the original window undo step in the stack, where it does nothing.
- C62 — The one-line NCBF wordmark sets 16 pt between its two runs, not the 17 pt of the spec, to match the vector
  artwork as the engine measures ink.
- C63 — The app crashed once (2026-12-03) during a `lumen scene.edit` through the control socket: `EXC_BREAKPOINT` in an
  `AsyncThrowingStream` closure inside `Network.framework`. Cause not found.
- C69 — Page motion keeps one renderer for each dynamic frame with no cap (`FrameMotionPolicy` only slows the frames),
  and the engine media caches stay after the motion stops. A window that no other window shows fully occluded gets no
  motion until it is in front.
- C71 — Escape on the toolbar Back button did not run, so Escape is on a hidden button in `ContentView.detail`. The page
  toolbar has four glass groups (five with `ReadOnlyButton`); the HIG advises three. `./scripts/launch-time.sh` misses
  its budget while another Lumen shows a moving page on the same Mac.
