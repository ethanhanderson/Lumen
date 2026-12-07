# CAVEATS

Open gaps only. Delete an entry when its gap closes. IDs are not reused.

- C1 — `ExportTests.stillWritesTheExactSize` and `StillOptionTests.stillPNG16ExactSizeTagAndDeterminismI4` render the
  live `youtube` scene from `../LumenApp/Libraries/ncbf/ncbf-brand` with its assets (helper `libraryScene`).
- C5 — I4 is tested for the track tags and the still color spaces. No test reads the tags on a decoded pixel buffer.
- C6 — I6 has no test. It needs a test that cancels while frames are on the GPU and checks that no buffer is freed early
  (for example with Metal validation on).
- C7 — `SeamVerifier.verify` is above McCabe 10 (complexity 17, in the SwiftLint baseline).
- C8 — `ExportTests.cancellingLeavesNoFile` cancels after `Task.sleep(for: .milliseconds(300))`; on a slow machine the
  export can finish first. Proposal: cancel from the `progress` callback.
- C9 — The `lumenexport` CLI has no test, including `analyze`, `--audio`, `--range audio` and `--set`.
- C10 — The 192 kb/s AAC rate of an audio video (I12) has no test: a pure tone encodes far below the target rate. The dB
  map constants (`AudioAnalyzer.bandFloor` and the others) were tuned by hand on one sermon MP3, not by a test.
- C11 — With `range` other than `.audio`, the audio track starts at the audio trim start and ends with the video, but the
  video scene time starts at the range start, so sound and picture are in sync only for `.audio`. Audio exports are not
  cancel-tested (I3 covers the shared path).
