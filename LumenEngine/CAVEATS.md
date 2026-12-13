# CAVEATS

Open gaps only. Delete an entry when its gap closes. IDs are not reused.

- C1 — 11 concurrency escape hatches are in `scripts/escape-hatch-baseline.txt`; each needs an invariant ID or removal.
- C3 — Old functions above McCabe 10: 27, in `.swiftlint-baseline.json`.
- C5 — The app and the engine decode scene files with two `SceneDocument` types and different rules (app CAVEATS C3).
  Proposal: one shared decoder.
- C6 — "The engine holds no scenes" (I-SCN-2) has no verifier.
- C7 — I-SHADER-3 checks the shape of each `[[buffer(1)]]` block, not that the composer sends the right number of `float4`
  for each component (for example 7 for `GlassExtra`). The compute param structs (`BloomChainParams`, `InkOffsetParams`,
  `InkBlurParams`, `BlurKitParams`, `VectorSDFParams`) have no GPU layout test. I-REN-5 has a test for `Line` only.
- C10 — `SceneDocument.init(from:)` does not check `schemaVersion`; only `decode(json:)` does. No test feeds schema 2.
- C12 — Alpha (I-REN-7): kernels are outside the source check; only `CutoutEdgeTests.everyComponentWritesPremultiplied`
  checks that they write premultiplied layers. The premultiplied branch of `fragment_MaskApply` has no test. Each
  `CutoutEdgeTests` run adds about 1.5 MB to `~/Library/Caches/Lumen/Media` until the cache prune removes it.
- C14 — `lumenctl` has no test. Its `live` command does not apply the own-asset-folder rule (app CAVEATS C11).
- C15 — Tests read live app scenes in `../LumenApp/Libraries/ncbf/<library>` (`Fixtures.appScenes`) and fixture copies
  that `scenelib fixtures` writes. A scene edit in the app can fail engine tests; refresh the fixtures and the tests together.
- C16 — `AudioSpectrum`, `Ripple` and `SoundForm` have no web reference. A track with an audio drive recomposes on every analysis frame;
  only the spectrum bands, the `Ripple` `audio` prop and the `SoundForm` bands avoid a recompose. `AudioAnalysis(data:)` throws `LumenEngineError.scene`, not an audio case.
- C-PERF — Load path: (1) a 20 to 49 megapixel progressive JPEG takes about 330 ms to decode the first time; only the
  caches hide it. (2) `~/Library/Caches/Lumen/Media` holds raw RGBA8 up to `MediaDiskCache.byteLimit` (3 GiB);
  `LUMEN_NO_MEDIA_DISK_CACHE=1` turns it off. (3) `examples/effects/illusion-envelope` is not deterministic: about one
  run in three, one pixel differs by 0.0005 (I-REN-4; cause not found). (4) A queued disk write lets a second process
  decode a photo again, and each queued write holds a copy of the photo; stale weak entries in
  `MediaByteCache.contentImages` and the hash memo in `MediaDiskCache` are never removed. (5) No test proves that a
  preload and the next render share one cache entry (I-REN-8). (6) `PipelineCache.prewarm` compiles with the synchronous Metal calls on GCD workers. With
  `makeRenderPipelineState(descriptor:completionHandler:)` the test run hung: ten threads waited in a synchronous compile.
  The cause is not found. (7) Each
  text is a canvas-size RGBA8 texture; a raster cropped to the text box needs a change to the draw path.
- C17 — `CanvasCompositor`: the exact copy (I-REN-10) test fails on a GPU with sRGB drift, and the blit is then the
  fallback. No test presents a drawable, and the other-device test is skipped on a Mac with one GPU. `CompositeQuad` is
  not `Sendable` (`MTLTexture` is not).
- C18 — Simulation components have no `kernelHistory_*` shader, so they hold no state, but `updateScene` still resets
  for them.
- C19 — `Tools/ReferenceRender/reference.sh scene` is not proven against the current libraries: the web library (v5.0.1
  and v4.0.5) rejects `examples/effects/gradient-maps` ("You must pass a child component into the GradientMap shader"),
  and draws `flow-liquid` black. Shader mode renders a web picture (checked with Glass).
- C20 — `WebV5PortTests` checks the Glass march secant step and the ACES clamp of `fragment_ToneMapAces` by the shader
  source text only: a render does not show the secant step (about 1e-6), and no harness calls `glassMarchField` directly.
- C21 — Analogue video passes (`AnalogSignal`, `VHSTape`, `CRT`, `Dither`): no reference compare exists (`reference.sh`
  covers only the web `shaders` library). The signal and tape maths clamp HDR colour to 0..1 (encoded), as the source
  does. `CRT` blends its cells into their average when a triad is under a few render pixels, so a small preview shows
  fewer cells than a large export (a size-dependent look, I-REN-4); its two-size test is missing.
  Not ported: the transitions (D01–D10, two pictures), the feedback looks (B12–B15, F05: no history buffers, C18), the
  wall of screens (E07: photographs), the tube's camera, bulge and housing, and the 20 SVG/CSS filters.
