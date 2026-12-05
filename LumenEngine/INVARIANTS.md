# INVARIANTS

## Shader interface (Swift ↔ Metal)

## I-SHADER-1 — Every shader name that Swift uses exists in `default.metallib`
Participants: `SceneComposer` (`DrawCall.entry`), `PassExecutor`, `PipelineCache`, `MetalContext`, `OutputTransform`, `EngineShaderLibrary`, `Shaders.metal`, `Shaders/Core/*.metal`
Enforced by: test (`ShaderInterfaceTests.swiftEntryNamesExist`)

## I-SHADER-2 — `[[buffer(0)]]` of every fragment is `ShaderUniforms` with the Swift layout
Member names, offsets, types, and size (112 bytes) equal `UniformStore.shaderFields`. `NodeUniforms.pack` writes through that layout.
Participants: `ShaderUniforms` (Shaders.metal), `UniformStore`, `NodeUniforms`, `BindSlot.uniforms`
Enforced by: test (`ShaderInterfaceTests.uniformBlockMatchesSwift`, Metal pipeline reflection; `LumenEngineTests.testSwiftUniformLayoutMatchesMetalProbe`)

## I-SHADER-3 — `[[buffer(1)]]` of every fragment is a run of `float4`
Each member is a `float4` or an array of `float4`, with no gap, so `FragmentResources.extended: [SIMD4<Float>]` binds it byte for byte.
Participants: `FragmentResources.extended`, `SceneComposer` (`glassExtended`, the other `*Extra` packers), every `*Extra` struct in Shaders.metal, `BindSlot.extendedUniforms`
Enforced by: test (`ShaderInterfaceTests.extendedBlockIsFloat4Run`). The element count for each component is not checked (CAVEATS C7).

## I-SHADER-4 — `OutputParams` (Output.metal) has the layout of `OutputTransform.Params`
Participants: `OutputTransform.Params`, `output_transform`
Enforced by: test (`ShaderInterfaceTests.outputParamsMatchSwift`; `OutputTransformTests.testParamsLayoutMatchesMetal` checks the Swift stride)

## I-SHADER-5 — `CompositeQuadUniforms` (Shaders.metal) has the layout of the Swift struct
Five `float4` (`outer`, `inner`, `color`, `outlineColor`, `params`), bound at `[[buffer(0)]]` of `vertexCompositeQuad` and `fragmentCompositeQuad`.
Participants: `CanvasCompositor`, `CompositeQuadUniforms`
Enforced by: test (`ShaderInterfaceTests.compositeQuadUniformsMatchSwift`)

## Rendering

## I-REN-1 — The render graph is linear Display P3 in `rgba16Float`, and only the output stage encodes
Every pass reads and writes `MetalContext.rttPixelFormat`. Hex colors convert from sRGB to linear P3; photos keep their file values. Only `output_transform` or the `bgra8Unorm_srgb` preview drawable applies a transfer curve.
Participants: `MetalContext`, `TexturePool`, `PassExecutor`, `OutputTransform`, `ShaderRenderer`
Enforced by: type (one `rttPixelFormat` constant); test (`testTransferCurves`, `testToneMapAndGamut`)

## I-REN-2 — ACES runs exactly once
WHEN `appliesSceneToneMap` is true THE composer SHALL add `fragment_ToneMapAces` as the last pass; WHEN false THE output transform SHALL apply it.
Participants: `ShaderRenderer.appliesSceneToneMap`, `SceneComposer.compose(_:appliesToneMap:)`, `OutputTransform`, exporters
Enforced by: test (`testAcesSceneEndsWithTheToneMapPass`, `testSceneToneMapInOutputStageMatchesBakedCurve`). LumenExport does not set the flag (CAVEATS C8).

## I-REN-3 — A pass never reads its own target, and every `rtt:` read has an earlier writer
Participants: `SceneComposer` (private `validate`), `IRStep.reads` and `.target`, `TexturePool`
Enforced by: runtime check (`validate` throws `LumenEngineError.hazard`); test (`testPassesDoNotReadTheirOwnOutput`, `testRenderTargetsAreReused`)

## I-REN-4 — A frame depends only on scene, props, time, and output size
Effects sized in canvas pixels multiply by `pixelScale` = target height ÷ canvas height (`ShaderUniforms.frame.x`). Step reuse gives the same pixels as a full render.
Participants: `PassExecutor`, `NodeUniforms.pack(pixelScale:)`, `TimelineEvaluator`, every pixel-sized fragment
Enforced by: test (`testAnimatedFramesAreDeterministic`, `testSceneFileMatchesAcrossRenderSizes`, `testGrainAndShadowsDoNotDependOnRenderSize`, `testWelcomeFramesEqualTheFullRender`)

## I-REN-5 — UV origin is the top left, y grows down, in JSON, the vertex shader, the composer, and SDF rows
This matches the web reference (`transformPosition`: top is 0) and SVG. A web-kit `1 - y` flip exists because the web UV is y-up; a Metal port drops it.
Participants: `vertexFullscreen`, `SceneComposer`, glass, `lineMask` (`Line`), `SDFFile`
Enforced by: test (`CoordinateTests.lineIsYDown`) for `Line`; other components: prose only

## I-REN-6 — Executor state stays on the render thread; background work touches only the shared caches
`PassExecutor`, `TexturePool`, and `ShaderRenderer` stay on the thread that renders. Work that leaves that thread captures only `Sendable` values and writes only to `MediaByteCache`, `MediaTextureCache`, or `MediaDiskCache`. `PassExecutor.prepareTogether` also collects its raster bytes in a local `PreparedRasters` (`Sendable`, behind a `Mutex`). It leaves in four places: `MediaUploads` (live photo and raster jobs; a concurrent queue, at most one job per key), `PassExecutor.prepareTogether` (decodes and rasters on all cores while the render thread waits), `MediaByteCache.fetchField(wait: false)` (a live shape field), and `ShaderRenderer.preloadMedia` (photos of later timeline layers).
Participants: `MediaUploads`, `PassExecutor` (`prefetchMedia`, `cachedImage`, `sizedRaster`), `MediaTextureCache`
Enforced by: type (Swift 6 language mode in `LumenEngine`: a non-`Sendable` capture in a `@Sendable` closure fails the build); test (`MediaUploadsTests.oneJobPerKey`)

## I-REN-8 — One rule gives the decode size of a photo
A preload and the render that follows use the same `MediaByteCache` key, so a photo is decoded once.
Participants: `MediaDecodeSize`, `PassExecutor` (`effectiveMaxEdge`), `ShaderRenderer.preloadSceneMedia(document:assetDirectory:renderSize:)`, `MediaByteCache`
Enforced by: code (`PassExecutor.effectiveMaxEdge`, `ShaderRenderer.render` and `preloadSceneMedia(document:assetDirectory:renderSize:)` all call `MediaDecodeSize.maxEdge`); test (`MediaCacheTests.decodeSize`). That a preload and a render meet on one cache entry is prose only (CAVEATS C-PERF)

## I-REN-9 — Cached media has the bytes of a decode
A photo or shape field from `MediaDiskCache`, or shared in memory between two paths with the same file content, is byte for byte what `MediaByteCache.decodeImage` or the field compile makes. The disk name holds the SHA-256 of the source file, the decode settings, the system build, and `MediaDiskCache.formatVersion`. Raise `formatVersion` in the change that changes a decode.
Participants: `MediaDiskCache`, `MediaByteCache` (`sharedImage`, `decodeVectorField`)
Enforced by: test (`MediaCacheTests.cachedPhotoIsTheDecode`); `lumenctl bench` hashes of every library scene, compared by hand before and after a change; the `formatVersion` rule is prose only

## I-REN-7 — Alpha: every layer is premultiplied
Every layer holds premultiplied linear colour: each render target a pass writes, each photo texture (`MediaByteCache.decodeImage`), each text raster (`TextRaster.bytes`), each blur chain, and the frame a host receives (`OutputTransform` reads it). Every blend is the premultiplied "over" (`PipelineCache`: one, one minus source alpha). In `Shaders.metal` a pass reads a layer only through `sampleLayer*` or `readLayer` (type `Premul`) and writes one only through `writeLayer`; a spatial pass filters `Premul` values as they are, a colour pass converts with `toStraight` and `toPremul` around its colour maths; opacity, wipe and mask scale all four channels (`scaleLayer`). A fragment that writes a field (distance, mask, weights) is declared `field4`, and a non-layer texture input is named `...Field`, `...Mask`, `...Lut`, `...Sdf` or `...Chain`.
Participants: the Alpha block of `Shaders.metal`, every fragment and kernel, `PipelineCache`, `MediaByteCache`, `TextRaster`, `ShaderRenderer.render(to:)`, `OutputTransform`
Enforced by: source check (`ShaderAlphaTests`), test (`AlphaConventionTests.frameIsPremultiplied`, `CutoutEdgeTests.softEdgeKeepsItsColour`, `OutputTransformTests.testAlphaModes`)

## I-REN-10 — A frame composited 1:1 is the frame texture
Byte-identical copy holds when the texture AND the target are `bgra8Unorm_srgb`, the texture is opaque (alpha 255 everywhere), `opacity == 1`, and `rect` has the texture's pixel size at a whole-pixel origin: every target pixel inside `rect` equals the texture pixel. That path has no decode/encode drift: the shader reads the texel under the pixel unfiltered (`readLayer`, mode 1) and the blend has source factor one, so for an opaque texel the result is `src * 1 + dst * 0`. A blit is not used: it would put the copy over later quads, and it cannot write a drawable with `framebufferOnly`. In every other case a texture holds premultiplied alpha and blends source-over onto what is behind it (the background or an earlier quad); `placeholder` is drawn only for a nil texture; a fractional origin is drawn bilinear; mip levels are whatever `generateMipmaps` produced (averaged in linear light for an sRGB format). Every texture is fully written before `draw` (the caller hands it over only after its render command buffer completed). The page background fills every pixel that no quad covers.
Participants: `CanvasCompositor` (`draw`), `vertexCompositeQuad`, `fragmentCompositeQuad`, `CompositeQuadUniforms`
Enforced by: test (`CanvasCompositorTests.testOneToOneCopyIsExactInsideAndBackgroundOutside`, `testOneToOneCopyIsExactForEveryByteValue` (all 256 values per channel), `testLaterQuadCoversAnExactCopy`, `testHalfSizeQuadReadsTheBlockAverageThroughMips`); layout: test (`ShaderInterfaceTests.compositeQuadUniformsMatchSwift`, I-SHADER-5)

## I-REN-11 — `updateScene` gives the pixels of `setScene`
For any valid scene JSON, after `updateScene(json:)` the next `render` gives the same pixels as `setScene(json:)` and `render` at the same time. Reuse of the per-pass cache is an optimisation that applies when the composed passes match. The call keeps the step cache and the clock. It does what `setScene` does (`resetSimulations`: clear the simulation history and the step cache) when a simulation exists in the old executor or in the new scene, or when the canvas changed: a kept simulation state would give other pixels than a fresh one. `PassExecutor` holds the textures of its step-cache media record, so a freed raster cannot give its identity to a new one.
Participants: `ShaderRenderer` (`updateScene`, `setScene`), `PassExecutor` (`planFrame`, `invalidateStepCache`, `resetSimulations`)
Enforced by: test (`SceneUpdateTests.testUpdateSceneEqualsSetSceneForAnEditedText`, `testUpdateSceneEqualsSetSceneForARenamedNode`, `testUpdateSceneEqualsSetSceneForACanvasSizeChange`, `testUpdateSceneEqualsSetSceneForARemovedNode`, `testUnchangedDocumentReusesEveryStep`: only the destination step runs, as in any steady frame)

## Audio

## I-AUD-1 — Audio bands enter a frame through the extended block, never through a recompose; evaluation is a pure function of (document, time, audio)
`TimelineEvaluator.evaluate(_:at:audio:)` gives the same document for the same (document, time, audio). `AudioSpectrum` bands are not scene props: `SceneComposer.withAudio` writes `analysis.frame(at: time)` into `DrawCall.extended` of the frame's copy of the IR, so a new audio frame changes the draw call, not the composition. The step cache reuses a spectrum step when its bands are equal.
Participants: `ShaderRenderer` (`frameIR`, `setAudioAnalysis`), `SceneComposer` (`withAudio`), `TimelineEvaluator`, `AudioAnalysis`, `fragment_AudioSpectrum` (`AudioSpectrumExtra`)
Enforced by: test (`AudioSpectrumTests.bandsDoNotRecompose`, `TimelineTests.testAudioDriveAddsTheBandAndIsAnimated`)

## I-CMP-ENABLED — A node whose `enabled` prop is off draws as a plain Group
`enabled` below 0.5 (or `false`) on any non-Group node keeps its id, children, `opacity` and `transform` and drops its own effect and filters, so a keyframed switch costs nothing while off (a glass wipe that waits off screen). No `enabled` prop counts as on.
Participants: `SceneComposer.disabledPassthrough(_:)`, `emit`, `TimelineEvaluator` (keyframes on `<node>.enabled`)
Enforced by: test (`GlassInteractionTests.testDisabledGlassDrawsOnlyItsChildren`)

## I-TML-WARM — Warm-up draws every moment where something new comes in
`TimelineEvaluator.warmupTimes` lists time 0, the middle of each eased key segment, and the end of each `hold` segment (a layer or an effect switches on), so a live run does not pay for their photos, pipelines and fields on the first frame that needs them.
Participants: `TimelineEvaluator.warmupTimes`, `ShaderRenderer.warmupMoments`, the app `PrepareJob`
Enforced by: test (`TimelineTests.testWarmupTimesIncludeHoldSwitches`)

## I-CMP-WIPE — A `wipe` prop hides one side of a node's layer behind a straight edge
`wipe: {position, angle (degrees, default 0), feather (canvas pixels, default 2)}` on any non-root node multiplies the layer's straight alpha by `smoothstep(s - f/2, s + f/2, dot(p, d))`. `p` is the pixel from the canvas centre in canvas pixels (y down), `d = (cos a, sin a)`, `s = (position - 0.5) * (|W cos a| + |H sin a|)`. It runs last, after `transform`, so the edge stays fixed to the canvas. Position at or below 0 adds no pass. Position at or above 1 drops the node like opacity 0 (photos still register). Otherwise exactly one `fragment_LinearWipe` step.
Participants: `SceneComposer.emit`, `SceneComposer.applyWipe`, `fragment_LinearWipe`, `TimelineEvaluator` (keyframes on `<node>.wipe.position`)
Enforced by: test (`WipeTests`)

## Scene input

## I-SCN-1 — The engine accepts only scene schema version 1
Participants: `SceneDocument.decode(json:)`, `ShaderRenderer.setScene(_:)`, `setScene(json:)`, `setScene(contentsOf:assetDirectory:)`
Enforced by: runtime check in `decode(json:)` only; no test (CAVEATS C10)

## I-SCN-2 — The engine holds no scenes; bare file names resolve only in the scene's asset folder
Participants: `ShaderRenderer.assetDirectory`, `MediaByteCache.resolve`, `SceneFiles`, `lumenctl` (`LibraryFolder` reads only a library folder it is given)
Enforced by: test (`testBareNamesResolveInTheSceneAssetFolder`, `testRendersASceneFileWithItsAssetFolder`); no scene ids in Sources: prose only (CAVEATS C6)

## I-SCN-3 — An `.svg` shape compiles to the same field as the web `.bin`
Participants: `SVGParser`, `SDFCompiler` (`.webCompatible`), `SDFFile`, `MediaByteCache.decodeVectorField`
Enforced by: test (`testGoldenBinsMatchCompiledSVG`, `testWebBinRoundTrip`, `testCacheRoundTripAndDeterminism`)

## Export
Stills and video moved to LumenExport (2026-11-08). Its I1–I4 and I9–I11 hold the export rules.

## Structure

## I-ENG-1 — Each target imports only its allowlist
`LumenEngine`: Foundation, Metal, QuartzCore, CoreGraphics, CoreText, ImageIO, simd, Accelerate, CryptoKit, Synchronization. `lumenctl`: Foundation and `LumenEngine`.
Participants: all Sources
Enforced by: verifier (`scripts/check-swift-structure.sh`)

## I-ENG-2 — Shaders come only from the build-time `default.metallib`
Participants: `MetalContext.loadLibrary`, `EngineShaderLibrary`
Enforced by: verifier (`scripts/check-swift-structure.sh` forbids `makeLibrary(source:)` and library file loads)

## I-ENG-3 — Tools are Swift; the package has no Python files
Enforced by: verifier (`scripts/check-swift-structure.sh`)

## I-ENG-4 — Concurrency escape hatches carry an invariant ID
Each `@unchecked Sendable`, `nonisolated(unsafe)`, or `@preconcurrency` has `// I-<ID>` on its line. The 13 that exist today are in `scripts/escape-hatch-baseline.txt` (CAVEATS C1).
Enforced by: verifier (`scripts/check-swift-structure.sh` fails on a new one)

## I-TXT-FONTS — A scene's `Fonts/` folder supplies any font family
`FontCatalog.font` scans the scene's `Fonts/` folder once (`.ttf`, `.otf`, `.ttc`), indexes the faces by family name (case-insensitive), and picks the face by weight and italic (a variable `wght` axis is set instead). A Text `fontWidth` above 0 sets the face's `wdth` axis too, clamped to its range; 0 leaves the face default, and a face without `wdth` ignores it. That font wins over a system font of the same family. The fonts use descriptors only: no process-wide registration. The Fraunces, Inter, and IBM Plex special cases run first; any other family falls back to Core Text.
Participants: `FontCatalog`, `TextRaster`, `TextSpec.fontDirectory`
Enforced by: test (`FontCatalogTests`)
