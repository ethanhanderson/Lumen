# CAVEATS

- C1 — `ExportTests.stillWritesTheExactSize` and `StillOptionTests.stillPNG16ExactSizeTagAndDeterminismI4` still render the live `youtube` scene from `../LumenApp/Libraries/ncbf/ncbf-brand` with its assets (helper `libraryScene`).
- C5 — I4 is tested for the track tags and the still color spaces. No test reads the tags on a decoded pixel buffer.
- C6 — I6 has no test. It needs a test that cancels while frames are on the GPU and checks that no buffer is freed early (for example with Metal validation on).
- C7 — An existing function above McCabe 10 (in the SwiftLint baseline, not new code): `SeamVerifier.verify` 17. `VideoExporter.export` is now split and under the limit; its baseline entry is stale.
- C8 — `ExportTests.cancellingLeavesNoFile` waits with `Task.sleep(for: .milliseconds(300))`. On a slow machine the export can finish first. Proposal: cancel from the `progress` callback.
- C9 — The `lumenexport` CLI has no test. It was checked by hand on 2026-11-08 (`still` JPEG sRGB supersample 2, `video --preset youtube-live`, `plan`).
- C10 — The 192 kb/s AAC rate of an audio video (I12) has no test: a pure tone encodes far below the target rate. The dB map constants (`AudioAnalyzer.bandFloor` and the others) were tuned by hand on one sermon MP3 (strong bands average 0.4 to 0.5 and the loudest band per frame has a median of 0.73), not by a test.
- C11 — With `range` other than `.audio`, the audio track starts at the audio trim start and ends with the video; the video scene time still starts at the range start, so the sound and the picture are in sync only for `.audio`. Audio exports are not cancel-tested (I3 covers the shared path).
- C12 — The `lumenexport analyze`, `--audio`, `--range audio`, and `--set` options have no test (see C9); checked by hand on 2026-11-16.
