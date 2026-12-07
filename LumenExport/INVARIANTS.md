# INVARIANTS

## I1 — Frame `i` shows scene time `start + i / fps`, with exact presentation times
`FrameClock` uses integer time only: whole rates use 1000 per frame in `fps × 1000`, NTSC rates use 1001. The file duration is `frames / fps` exactly.
Participants: `FrameClock`, `VideoExporter.export`, `SeamVerifier.verify`
Enforced by: test (`FrameClockTests`, `ExportTests.aClosedLoopExportsAndVerifies` checks `presentationTimesExact`)

## I2 — A `.loop` export writes exactly one repeat, or refuses before the first frame
WHEN `range == .loop` THE exporter SHALL write `LoopSpec.duration × fps` frames, and SHALL throw `ExportError.notALoop` before it renders any frame if the loop does not close or is not a whole number of frames.
Participants: `LoopAnalyzer.analyze`, `LoopSpec.frameCount(fps:)`, `VideoExporter.export`
Enforced by: test (`ExportTests.aTrackThatDoesNotCloseIsRefusedBeforeRendering`, `aLoopThatIsNotWholeFramesIsRefused`, `aClosedLoopExportsAndVerifies`)

## I3 — No partial file at the destination
An export writes to a hidden temporary file beside the destination and moves it into place only after it is complete. On an error or a cancel, the temporary file is removed and the destination is unchanged.
Participants: `AtomicOutput.place`, `StillExporter.export`, `VideoExporter.export`
Enforced by: test (`ExportTests.cancellingLeavesNoFile`, `aTrackThatDoesNotCloseIsRefusedBeforeRendering`)

## I4 — The color tags name the transfer that the output transform applied
Video `sdrP3`: P3 D65 primaries, BT.709 transfer and matrix; `sdrRec709`: BT.709 primaries, transfer, and matrix; `hlg` and `pq`: BT.2020 primaries and matrix with the HLG or PQ transfer. The same tags go on the track and on every pixel buffer, and they name the `OutputEncoding` the transform applied. Still: the file's color space names `StillColor`.
Participants: `VideoSettings.outputSettings`, `VideoSettings.tag(_:)`, `VideoSettings.encoding(background:sceneACES:)`, `StillLayout.encoding(toneMap:background:)`, `StillLayout.colorSpace`, `FrameRenderer.stillImage(at:encoding:layout:)`
Enforced by: test for the track tags (`ExportTests.aClosedLoopExportsAndVerifies`, `VideoOptionTests.proResFrameCountAndColorTagsI1I4`, `VideoOptionTests.colorModeTrackTagsI4`) and the still color space and depth (`StillOptionTests.everyStillFormatWritesItsDepthAndColorI4`, `StillOptionTests.stillPNG16ExactSizeTagAndDeterminismI4`); prose only for the pixel-buffer tags (CAVEATS C5)

## I5 — The engine renderer stays inside one actor
`ShaderRenderer` and `OutputTransform` are not `Sendable`. Only `actor FrameRenderer` holds them. Only `Sendable` values leave the actor: `CGImage`, `FrameRenderer.Submitted`.
Participants: `FrameRenderer`, `StillExporter`, `VideoExporter`
Enforced by: type (Swift 6 language mode isolation checks)

## I6 — GPU work that was committed finishes before its buffers are released
A pixel buffer and its `CVMetalTexture` stay alive until the command buffer that writes them completes, also on an error or a cancel.
Participants: `FrameRenderer.submit`, `GPUFence`, `VideoExporter.export` (`settle`)
Enforced by: prose only (CAVEATS C6). `GPUFence.wait()` ignores task cancellation by design.

## I7 — A missing photo or shape field fails the export
`FrameRenderer` throws `ExportError.scene` if `ShaderRenderer.mediaWarnings` is not empty after a frame, so no file looks complete while it is not.
Participants: `FrameRenderer.encodeFrame(at:in:)`, `ShaderRenderer.mediaWarnings` (LumenEngine)
Enforced by: runtime check (`FrameRenderer.encodeFrame`, before the command buffer is committed); no test

## I8 — Concurrency escape hatches carry an invariant ID
Each `@unchecked Sendable`, `nonisolated(unsafe)`, or `@preconcurrency` has `// I<n>` on the same line, and that invariant explains why it is safe.
Participants: `FrameRenderer.WrappedTexture` (I6). `GPUFence` uses `Synchronization.Mutex`, with no escape hatch.
Enforced by: verifier (`scripts/check-swift-structure.sh`)

## I9 — Scene edits apply after the scene loads; the hide list applies only to video
`StillJob.edits` and `VideoJob.edits` change props on the loaded scene, never the scene file. `SceneEdit.hide` sets `opacity` 0 on each listed node; the app passes it only for video (`export.video.hide`).
Participants: `SceneEdit`, `FrameRenderer.init` (`ShaderRenderer.setParameter`), `StillExporter`, `VideoExporter`, the app's `AppExport`
Enforced by: test (`StillOptionTests.sceneEditHideRemovesANodeI9`: a hidden node is absent from the frame, and the scene file is unchanged)

## I10 — A video has an audio track if and only if `silentAudio` or `audio` is set
`silentAudio` and `audio` exclude each other (`VideoJob.validate`). The `silentAudio` track is AAC stereo, 44.1 kHz, 128 kb/s, silent, and as long as the video. See I12 for the `audio` track.
Participants: `VideoJob.silentAudio`, `VideoJob.audio`, `VideoFile.open`, `SilentAudio`, `AudioTrack`
Enforced by: test (`VideoOptionTests.youTubeLiveFileHasExactGOPAndSilentAudioI10I11`, `VideoOptionTests.noSilentAudioMeansNoAudioTrackI10`)

## I11 — The YouTube Live preset matches the ingest rules
H.264 in `.mp4`, constant bit rate at `youtubeLiveBitrate`, a keyframe every `round(2 × fps)` frames, Rec. 709 SDR, silent audio.
Participants: `VideoJob.youtubeLive`, `VideoJob.youtubeLiveBitrate`, `VideoExporter`
Enforced by: test (`VideoOptionTests.youTubeLivePresetRatesI11`, `VideoOptionTests.youTubeLiveFileHasExactGOPAndSilentAudioI10I11`)

## I12 — Audio sync: the video, its sound, and its analysis share time 0
With `VideoJob.audio`, the file has one AAC stereo 48 kHz track (192 kb/s) that holds exactly the trimmed audio (`start`...`end`, clamped to the file) from time 0, and its duration matches the video duration within one video frame. With `range == .audio` the video has `ceil(duration × fps)` frames. Frame `i` reads `AudioAnalysis.frame(at: i / fps)`, and the same `AudioAnalyzer` output drives preview and export, so a frame is the same in both.
Participants: `AudioAnalyzer.analyze`, `AudioAnalyzer.cachedAnalysis`, `AudioTrack.feed`, `VideoExporter.export`, `VideoJob.Range.audio`, `FrameRenderer.init(audio:)`
Enforced by: test (`AudioVideoTests.audioVideoHasOneAudioTrackAsLongAsTheVideoI12`: one audio track, 48 kHz stereo AAC, audio within 1/fps of video; `AudioAnalysisTests.frameCountDurationAndRange`, `onsetIsWithinTwoAnalysisFrames`, `trimDurationAndDeterminism`). The 192 kb/s rate is not tested (CAVEATS C10).
