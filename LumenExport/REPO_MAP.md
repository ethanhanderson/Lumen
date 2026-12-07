# REPO_MAP

LumenExport writes finished files from Lumen scenes: a still (PNG, TIFF, OpenEXR, HEIF, or JPEG), or a ProRes, HEVC, or H.264 `.mov` or `.mp4` with exact frame times.
A loop export proves first that the scene repeats, then writes exactly one repeat, so the file plays as a seamless loop.
It is a separate package and the one export engine: the app, `scenelib`, and the `lumenexport` CLI use it. It depends on LumenEngine by path.

Toolchain: Swift tools 6.4, Swift 6 language mode, macOS 27, warnings as errors.

## Capabilities
- **timing** — `Sources/LumenExport/` — target `LumenExport`, nonisolated — exact frame times.
  - `FrameClock.swift` — `struct FrameClock { init(fps:) throws; time(of:) -> CMTime; seconds(of:start:) -> Double }`
- **loop analysis** — `Sources/LumenExport/` — proves that a scene repeats and finds its period.
  - `LoopAnalysis.swift` — `struct LoopSpec { frameCount(fps:) -> Int? }`, `enum LoopAnalyzer { analyze(_: SceneDocument) throws -> LoopSpec }`
- **scene input** — `Sources/LumenExport/` — reads one scene file and its asset folder.
  - `SceneSource.swift` — `enum SceneSource { case file(URL, assetDirectory:); case json(Data, assetDirectory:); document() throws -> SceneDocument; defaults() throws -> SceneDefaults }`, internal `struct LoadedScene` (background in linear Display P3, `acesToneMap`)
- **export options** — `Sources/LumenExport/` — still formats, still color, scene edits, scene defaults.
  - `ExportOptions.swift` — `enum StillFormat`, `enum StillColor`, `struct SceneEdit { static hide(_:) }`, `struct SceneDefaults` (internal `init(document:)`, `background(_:)`)
- **rendering** — `Sources/LumenExport/` — `actor FrameRenderer` owns the non-`Sendable` engine.
  - `FrameRenderer.swift` — `actor FrameRenderer { init(scene:width:height:supersample:ringSize:edits:appliesSceneToneMap:audio:); stillImage(at:encoding:layout:) -> CGImage; submit(time:frameIndex:into:format:encoding:) -> Submitted }`
  - `GPUFence.swift` — `final class GPUFence: Sendable { signal(error:); wait() async throws }` (state in a `Mutex`)
- **still export** — `Sources/LumenExport/` — one frame in any `StillFormat`.
  - `StillExport.swift` — `struct StillJob { validate() }`, `struct StillReport`, `enum StillExporter { export(_:) async throws -> StillReport }`, internal `struct StillToneMap` (scene tone map rule), internal `struct StillLayout` (pixel layout, color space, encoding)
- **video export** — `Sources/LumenExport/` — `.mov` and `.mp4` writer with GPU frames in flight.
  - `VideoJob.swift` — `struct VideoJob { enum Range (loop, seconds, audio); audio: AudioTrackSpec?; audioCacheDirectory; enum Codec; enum Container; enum ColorMode; static youtubeLive(...); static youtubeLiveBitrate(height:fps:) }`, `struct ExportProgress`, `struct VideoReport`
  - `VideoSettings.swift` — internal `struct VideoSettings` (codec, pixel format, color tags, bit rate, GOP, CBR, encoding)
  - `VideoExporter.swift` — `enum VideoExporter { export(_:progress:) async throws -> VideoReport }`, private `FrameWriter`, private `VideoFile` (writer, temporary file, audio task)
  - `SilentAudio.swift` — internal `enum SilentAudio` (AAC stereo silence through `AVAssetWriterInput.SampleBufferReceiver`)
- **audio analysis** — `Sources/LumenExport/` — decodes a sermon audio file and analyses it into a LumenEngine `AudioAnalysis` (FFT spectrum); the one analyzer for preview and export.
  - `AudioAnalyzer.swift` — `enum AudioAnalyzer { frameRate (60); bandCount (48); analyze(url:start:end:) async throws -> AudioAnalysis; cachedAnalysis(url:start:end:cacheDirectory:) async throws -> AudioAnalysis }` (streams the file with `AVAudioFile`; Hann window, `vDSP` real FFT 2048, 48 log bands 60 Hz to 8 kHz (a band above the Nyquist frequency of a low-rate file stays 0), dB map, attack 0.5 and release 0.12)
  - `AudioTrack.swift` — internal `enum AudioTrack` (the trimmed source re-encoded as AAC stereo 48 kHz 192 kb/s from time 0, through `AVAssetReader` and `AVAssetWriterInput.SampleBufferReceiver`)
  - `VideoJob.swift` also holds `struct AudioTrackSpec { url; start; end; static from(scene:) }`
- **verification** — `Sources/LumenExport/` — decodes a finished file and checks the container and the loop seam.
  - `SeamVerifier.swift` — `struct SeamReport`, `enum SeamVerifier { verify(_:expectedFrames:fps:width:height:...) throws -> SeamReport }`
- **file output** — `Sources/LumenExport/` — `AtomicOutput.swift` — internal `enum AtomicOutput { place(_:at:) throws }`
- **errors** — `Sources/LumenExport/` — `ExportError.swift` — `enum ExportError: Error` (options, scene, notALoop, render, encode, cancelled; `exitCode`)
- **CLI** — `Sources/LumenExportCLI/` — executable `lumenexport` — `still`, `video` (`--preset youtube-live`, `--audio`, `--audio-in`, `--audio-out`, `--range audio`, `--set node.prop=value`), `analyze` (audio timing), `plan`, `verify`; JSON event lines; flags as the old `lumenctl still/video`.
  - `main.swift` — usage and dispatch; `Arguments.swift` — `struct Arguments`, `emit`, `fail`; `Scenes.swift` — `sceneSource`, `libraryAssetDirectory`, `sceneVideoHides`; `Commands.swift` — `still`, `video`, `videoJob`, `videoRange`, `audioSpec`, `analyze`, `verify`, `plan`

## Shared types
- `SceneDocument`, `SceneTimeline`, `ShaderRenderer`, `OutputTransform`, `OutputEncoding`, `WorkingColor` — from LumenEngine. See the LumenEngine `REPO_MAP.md`.
- `ExportError` — every public throwing function in this package throws only this type.

## Data flow
Inside the package:
- SceneSource -> LoopAnalyzer : SceneDocument
- SceneSource -> FrameRenderer : LoadedScene (Sendable, crosses into the actor)
- FrameClock -> VideoExporter : CMTime and scene seconds per frame index
- FrameRenderer -> ShaderRenderer : `encode(to:in:)` of each frame and its `OutputTransform` go into one command buffer from `ShaderRenderer.commandQueue`; stills commit and wait, video commits and hands back the fence
- FrameRenderer -> VideoExporter : FrameRenderer.Submitted (Sendable fence token)
- FrameRenderer -> StillExporter : CGImage
- VideoExporter -> AVAssetWriter : CVReadOnlyPixelBuffer (64RGBALE, or 32BGRA for H.264 and HEVC with alpha; color tags from VideoSettings); silent AAC CMReadySampleBuffer when `silentAudio`
- AudioAnalyzer -> VideoExporter : `AudioAnalysis` (Sendable; read from the cache in `VideoJob.audioCacheDirectory` or `LumenAudioCache` in the temporary directory)
- VideoExporter -> FrameRenderer : `AudioAnalysis` (`init(audio:)` calls `ShaderRenderer.setAudioAnalysis` inside the actor)
- AVAssetReader (source file) -> AudioTrack -> AVAssetWriter : 16-bit PCM 48 kHz stereo, stamped from 0, encoded as AAC
- VideoExporter / StillExporter -> AtomicOutput : temporary file URL
- LumenExport -> lumenexport CLI : StillJob, VideoJob, SeamReport

Across the three Lumen packages (frozen while this conversion runs):
- LumenEngine -> LumenExport : `SceneDocument.decode(json:)`, `SceneDocument.root`, `.timeline`, `.canvas`; `ShaderRenderer(device:)`, `.assetDirectory`, `.setScene(_:)`, `.setTime(_:)`, `.render(to: .texture(_))`, `.mediaWarnings`; `OutputTransform(device:)`, `.encode(source:destination:encoding:frameIndex:commandBuffer:)`; `OutputEncoding`; `WorkingColor.linearSRGB(hex:)`; `SceneTimeline`, `TimelineTrack`
- LumenEngine -> LumenExport (audio) : `AudioAnalysis` (`init`, `encoded()`, `init(data:)`), `ShaderRenderer.setAudioAnalysis(_:)`, `SceneDocument.audio` (`SceneAudio`), `SceneMeta.Kind.video`
- LumenExport -> Lumen app (audio) : `AudioAnalyzer.analyze` and `cachedAnalysis` (preview), `AudioTrackSpec`, `VideoJob.audio`, `VideoJob.Range.audio`
- LumenExport -> Lumen app : `StillExporter`, `VideoExporter`, `StillJob`, `VideoJob`, `SceneSource`, `SceneEdit`, `ExportProgress`, `ExportError` (see the Lumen `REPO_MAP.md`)
- LumenExport -> scenelib : `StillExporter.export(_:)`, `StillJob`
- LumenExport -> sermon-thumbnail skill : `lumenexport still` (`render.sh`)
- Lumen/Libraries -> LumenExport tests : one scene (`youtube`, found by id in `libraryScene`) read by path in `ExportTests.stillWritesTheExactSize` and `StillOptionTests.stillPNG16ExactSizeTagAndDeterminismI4`; loop tests use pinned fixtures

## Tests
- `FrameClock` — `Tests/LumenExportTests/LoopTests.swift` (suite "Frame clock") — `swift test --filter FrameClockTests`
- `LoopAnalyzer`, `LoopSpec` — `Tests/LumenExportTests/LoopTests.swift` (suite "Loop analysis", pinned scenes in `Tests/LumenExportTests/Fixtures/`) — `swift test --filter LoopAnalysisTests`
- `StillExporter`, `VideoExporter`, `SeamVerifier`, `AtomicOutput`, `FrameRenderer`, `GPUFence`, `VideoSettings` — `Tests/LumenExportTests/ExportTests.swift` (suite "Export") — `swift test --filter ExportTests`
- flow scene file -> loop check -> `.mov` -> verify — `ExportTests.aClosedLoopExportsAndVerifies` — `swift test --filter ExportTests`
- Still formats, `StillJob.validate`, `SceneEdit.hide`, `.json` source, `defaults()`, `exitCode` — `Tests/LumenExportTests/OptionTests.swift` (suite "Still options") — `swift test --filter StillOptionTests`
- Video codecs, color modes, alpha, YouTube Live preset, silent audio, `VideoJob.validate` — `Tests/LumenExportTests/VideoOptionTests.swift` (suite "Video options") — `swift test --filter VideoOptionTests`
- `SceneSource`, `ExportError` — covered by all test files — `swift test`
- `lumenexport` CLI — no test. Smoke check: `swift run lumenexport` prints the usage and exits 1; `lumenexport plan --scene <file>` prints one JSON line.
- `AudioAnalyzer` — `Tests/LumenExportTests/AudioTests.swift` (suite "Audio analysis": frame count, range, tone peak band, silence, onset, trim, determinism, long file, errors, cache) — `swift test --filter AudioAnalysisTests`
- `AudioTrack`, `AudioTrackSpec`, `VideoJob.Range.audio`, `VideoJob.audio` — `Tests/LumenExportTests/AudioTests.swift` (suite "Audio video": audio sync I12, validate, scene audio block) — `swift test --filter AudioVideoTests`
- verifiers — `./scripts/verify.sh`

## External contracts
- Output files: stills in `StillFormat` with the color space of `StillColor` (default PNG, 16 bits per channel, Display P3, no alpha). Video: `.mov` or `.mp4` with one video track in a `VideoJob.Codec`, and one audio track only with `silentAudio` (silent AAC, 44.1 kHz) or `audio` (AAC stereo 48 kHz 192 kb/s, the trimmed file from time 0, as long as the video within one frame: I12); color tags per `ColorMode` (default P3 D65 primaries, BT.709 transfer, BT.709 matrix). Loop files are checked by `SeamVerifier`.
- Input: scene schema v1 JSON. The schema belongs to the app: see the Lumen `REPO_MAP.md`.

## Structural constraints
- Depends on LumenEngine by path — reason: the user keeps the three projects separate; the engine package cannot depend on this one (a cycle). Verifier: `Package.swift` declares only the `LumenEngine` product.
- Swift 6 language mode — reason: the user asked for the latest language version; data races are build errors. Verifier: tools version 6.2 in `Package.swift`.
- `ShaderRenderer` lives only inside `actor FrameRenderer` — reason: it is not `Sendable`. Verifier: the Swift 6 compiler (I5).
- Concurrency escape hatches need an invariant ID on the same line. Verifier: `scripts/check-swift-structure.sh`.
