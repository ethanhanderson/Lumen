# REPO_MAP

LumenEngine is the native Metal renderer behind the Lumen app. It replaces the web `shaders` runtime for three jobs: live preview, stills, and video.
The web library is the visual reference. The engine matches it first, then beats it on quality and speed; each native difference is deliberate.
The engine holds no scenes. A host passes one scene file (or document) and that scene's asset folder.

Toolchain: Swift tools 6.4, macOS 27 (Metal 4.1 shaders), Metal only, warnings as errors. Language mode: Swift 6 for every target.

## Capabilities
- **renderer API** — `Sources/LumenEngine/` — target `LumenEngine` — the public surface that hosts call.
  - `ShaderRenderer.swift` — `final class ShaderRenderer { init(device:); setScene(_:) / setScene(json:) / updateScene(json:) / setScene(contentsOf:assetDirectory:); setTime(_:); advanceTime(by:); render(to: RenderDestination); encode(to:in:); commandQueue; renderFrame(to:delta:); renderOffscreen(size:); setParameter(_:value:nodeID:); beginLoop(_:); renderNextLoopFrame(); readLinearPixels(from:); assetDirectory; mediaWarnings; waitsForMedia; lastFrameReady; sourceImageMaxEdge; warmupMoments; resetFrameReuse(); releaseIdle(); setAudioAnalysis(_:); audioAnalysis; appliesSceneToneMap; static componentCatalog, listShaders(), listParameters(shader:), preloadSceneMedia(document:assetDirectory:), preloadSceneMedia(document:assetDirectory:renderSize:) }`, `enum RenderDestination`
- **canvas compositor** — `Sources/LumenEngine/CanvasCompositor.swift` — quads of cached frames onto one target in one render pass (I-REN-10).
  - `struct CompositeQuad` (`texture`, `rect`, `opacity`, `placeholder`, `outlineWidth`, `outlineColor`), `final class CanvasCompositor { init(device:); draw(_:background:to:) (pipelines for `bgra8Unorm_srgb` and `rgba16Float` built in `init`; a texture of another device is `.scene`); makeFrameTexture(width:height:mipmapped:); generateMipmaps(for:) }`; shader entries `vertexCompositeQuad`, `fragmentCompositeQuad` (`CompositeQuadUniforms`, I-SHADER-5); `PipelineCache.pipeline(entry:format:blend:vertexEntry:)`
- **scene model** — `Sources/LumenEngine/Scene/` — schema v1 decode, timeline, component registry.
  - `SceneDocument.swift` — `struct SceneDocument { static decode(json:); audio }`, `SceneNode`, `SceneMeta` (`Kind` has `video`), `SceneAudio`, `CanvasSpec`, `SceneAssets`, `ExportBlock`, `ExportToggle`, `enum JSONValue`, `RenderSize`, `ColorWorkingSpace`, `WorkingColor`
  - `Timeline.swift` — `SceneTimeline` (`markers`), `TimelineMarker`, `TimelineTrack` (`audio`), `TimelineKey` (`Ease`: `bezier`, `back`, `spring`; `bezier` handles), `TimelineWave`, `TimelineAudioDrive`, `enum TimelineEvaluator` (`evaluate(_:at:audio:)`, `value(of:at:audio:)`)
  - `AudioAnalysis.swift` — `struct AudioAnalysis` (host-computed levels and bands; `frame(at:)`, `encoded()`, `init(data:)`), `struct AudioFrame`. The engine does not decode audio (I-ENG-1).
  - `ComponentRegistry.swift` — `enum ComponentRegistry` (36 records), `ComponentRecord`, `ComponentStatus`, `DrawKind`
  - `ShaderCatalog.swift` — `ShaderParameter`, `LoopSpec`, `RenderedLoopFrame`; data in `Resources/ShaderParameters.json`
  - `SceneFiles.swift`, `TextSpec.swift`, `FontCatalog.swift`, `GeneratedPorts.swift`
- **composition** — `Sources/LumenEngine/Composition/` — scene graph to pass list (IR). Any node takes a keyframeable `enabled` switch (I-CMP-ENABLED).
  - `SceneComposer.swift` — `enum SceneComposer { compose(_:appliesToneMap:) throws -> CompositionIR; withAudio(_:analysis:time:) }` (private `validate` checks pass reads; the `wipe` prop adds one `fragment_LinearWipe` step, I-CMP-WIPE), `enum IRStep` (6 kinds; `pipelineKeys(rttFormat:destinationFormats:)` lists its pipelines, also on `CompositionIR`, I-REN-12), `DrawCall`, `BloomCall`, `BloomChainCall`, `InkFieldCall`, `HaloFieldCall`, `MediaJob`
  - `FragmentVariant.swift` — `enum FragmentVariant { all; enum Lens (feature bits); constant(for:enabled:); mask(for:) }`: the function-constant mask of a draw (I-REN-14)
  - `AnalogVideo.swift` — `enum AnalogVideo { pack(_:props:uniforms:extended:) }`: props to uniforms of the analogue video passes `AnalogSignal` (VHS Productions A01–A12, A16, A17), `VHSTape` (A13), `CRT` (E01–E06, flat and face on) and `Dither` (A15); ported from VHS Productions (MIT, Dmitry Kurash). The layouts in its doc comments are the contract with `fragment_AnalogSignal` (`AnalogSignalExtra` at `[[buffer(1)]]`), `fragment_VHSTape`, `fragment_CRT` and `fragment_Dither`. Noise seeds come from the frame number (`analogFrame`); `fps` 0 holds a pass on frame 0, so a still keeps one frame that `seed` picks.
- **GPU execution** — `Sources/LumenEngine/Metal/` — runs the IR on Metal.
  - `MetalContext.swift` — `final class MetalContext { shared(device:); library; pipelines; rttPixelFormat = .rgba16Float; previewPixelFormat = .bgra8Unorm_srgb }`, `enum LumenEngineError`
  - `PassExecutor.swift` — `final class PassExecutor`, `enum BindSlot`, `struct FragmentResources` (the only bind path); demand boxes for a pass read only by a `fragment_NodeTransform` (`demandBoxes`, `transformReadBox`, I-REN-14)
  - `MediaUploads.swift` — `final class MediaUploads: Sendable { start(_:_:) -> Bool; uploadBytes(...); uploadMipped(...) }` — the only executor state that leaves the render thread (I-REN-6)
  - `MediaDecodeSize.swift` — `enum MediaDecodeSize { maxEdge(requested:canvasLongEdge:) }` (I-REN-8); `MediaDiskCache.swift` — `enum MediaDiskCache { contentHash(of:stamp:); name(contentHash:settings:kind:); read(_:bytesPerPixel:); write(_:width:height:payload:); configure(directory:disabled:); flush() }` (decoded photos and shape fields in `~/Library/Caches/Lumen/Media`, I-REN-9)
  - `PipelineCache.swift` — `enum PipelineKey { render(entry:format:blend:vertexEntry:vectorShape:variant:), compute(name:) }` (`vectorShape` sets function constant 0, Glass only; `variant` sets function constant 1, the feature mask of `fragment_LensDistortion`, I-REN-14; every fragment is specialized because Glass declares the constant), `PipelineCache { pipeline(...); compute(name:); prewarm(_:) }` (async compile, returns at once)
  - `TexturePool.swift`, `MediaByteCache.swift`, `MediaTextureCache.swift`, `BlurKit.swift`, `TextRaster.swift`, `PixelOps.swift`, `FrameReadback.swift`
  - `SimulationHistory.swift` — ping-pong history buffers; no `kernelHistory_<Name>` exists yet, so no state advances
- **uniforms** — `Sources/LumenEngine/Uniforms/UniformStore.swift` — `enum UniformStore { layout(_:); pack(_:); shaderFields }`, `struct NodeUniforms { pack(time:viewport:pixelScale:) }`, `enum FieldType`
- **output transform** — `Sources/LumenEngine/Output/OutputTransform.swift` — `final class OutputTransform { encode(source:destination:encoding:frameIndex:commandBuffer:) }`, `struct OutputEncoding` (`Transfer`, `Gamut`, `ToneMap`, `Alpha`)
- **masks** — `Sources/LumenEngine/Mask/` — `MaskSpec`, `MaskGeometry`, `MaskCurves`, `BannerMask`
- **vector and SDF** — `Sources/LumenEngine/Vector/` — SVG and PDF paths to signed distance fields.
  - `SVGParser.swift`, `PDFPathExtractor.swift`, `VectorShape.swift` (`VectorShape`, `VectorSource`, `VectorError`), `ContourTracer.swift`
  - `SDFCompiler.swift` — `final class SDFCompiler`, `SDFCompileOptions` (`.webCompatible`), `SDFField`, `enum EngineShaderLibrary`
  - `SDFFile.swift` — `enum SDFFile` (`.bin` read and write), `final class SDFCache`
  - `VectorOutline.swift`, `OutlineGrid.swift`, `VectorShapeBuffers.swift` — live vector Glass shapes (I-VEC-LIVE): `VectorOutline` (exact union boundary), `OutlineGrid` (192 cells a side; per cell the segment list, a `lowerBound` and the centre sign, built top down in 2 to 9 ms a shape; `signedDistance(_:in:exactBand:)` is the CPU mirror of `outlineDistance`), `VectorShapeBuffers` (the two GPU buffers, the cells and the segments of each cell; `placeholder(device:)`). `Metal/VectorBufferCache.swift` — `VectorBufferCache` (`MetalContext.vectorShapes`): the buffers by SVG content hash.
- **shaders** — `Sources/LumenEngine/Shaders.metal`, `Shaders/Core/Output.metal`, `Shaders/Core/VectorSDF.metal`, `Shaders/Core/VectorOutline.h` (`outlineDistance`, included by Glass) and `VectorOutline.metal` (test probe) — compiled at build time into `default.metallib`. See "Shader interface" below.
- **CLI** — `Sources/lumenctl/main.swift` — executable `lumenctl` (`live`, `sdf`, `catalog`, `scenes <library folder>`, `bench <library folder>`, `bench-diff <dump a> <dump b>`), `struct Arguments`, `enum LibraryFolder`. Stills and video: `lumenexport` in LumenExport.
- **reference tools** — `Tools/ReferenceRender/` — `reference.sh` (fetches the web `shaders` library, renders the reference and the Metal picture, prints the difference), `render.mjs`, `render-scene.mjs`, `entry.js`, `patch-preset.swift`, `compare.swift`.
- **public API baseline** — `api/LumenEngine.json` — the `swift-api-digester` dump of the `LumenEngine` module; `scripts/api-check.sh` fails on a breaking change against it, `--update` writes it.

## Shared types
- `SceneDocument` (schema v1) is the engine's decoder of the scene format that the app owns. The app has its own `LumenComponents.SceneDocument` (CAVEATS C5).
- `IRStep` and `DrawCall` — every pass, whatever the component.
- `FragmentResources` and `BindSlot` — every fullscreen draw binds through them.

## Shader interface (Swift ↔ Metal)
- Alpha (I-REN-7): every layer is premultiplied. The "Alpha" block at the top of `Shaders.metal` (`layer2d`, `field4`, `Premul`, `Straight`, `sampleLayer*`, `readLayer`, `writeLayer`, `toStraight`, `toPremul`, `scaleLayer`, `overLayer`, `mixLayer`, `clearLayer`) is the only path to a layer.
- Fullscreen fragments: `vertexFullscreen` + `fragment_<Name>`; `[[buffer(0)]]` `ShaderUniforms` (112 bytes, `UniformStore.shaderFields`); optional `[[buffer(1)]]` run of `float4` (`FragmentResources.extended`); `[[texture(n)]]` the pass reads in order; `[[sampler(0)]]` linear clamp. Slots: `BindSlot`.
- Compute: `kernelClearTexture`, bloom and ink kernels; `output_transform` with `OutputParams` = `OutputTransform.Params`; `vectorsdf_distance` with `VectorSDFParams` = `SDFCompiler.Params`.
- Entry names are string literals in Swift. `ShaderInterfaceTests` checks names and layouts against the compiled library (I-SHADER-1 to 4).
- The Metal language version follows the deployment target (SwiftPM passes no `-std` flag): macOS 26 → Metal 4.0, macOS 27 → 4.1. `.macOS(.v27)` needs tools 6.4.

## Data flow
Inside the package:
- SceneDocument -> SceneComposer : SceneDocument + evaluated props at time t (TimelineEvaluator)
- SceneComposer -> PassExecutor : CompositionIR ([IRStep]); `withAudio` patches each `AudioSpectrum` extended block with the bands of `AudioAnalysis.frame(at: time)`, resampled to its bar count by `spectrumBars`, on the frame's copy (I-AUD-1)
- Host -> ShaderRenderer : `AudioAnalysis` (`setAudioAnalysis`); TimelineEvaluator reads it for audio-driven tracks
- UniformStore / NodeUniforms -> PassExecutor : Data (ShaderUniforms bytes), [SIMD4<Float>] (extended block)
- PassExecutor -> Metal : MTLRenderPipelineState per (entry, pixel format, blend) from PipelineCache
- ShaderRenderer (scene load, `updateScene`, tone-map change) -> PipelineCache : `prewarm(CompositionIR.pipelineKeys)` off the render thread; an animated scene also composes its `warmupTimes` in the background (I-REN-12)
- Vector -> MediaByteCache : `VectorGeometry` (outline and grid, no texture) from an `.svg` Glass source at scene load; `MediaByteCache` -> `VectorBufferCache` -> `PassExecutor` : `VectorShapeBuffers`, bound at `[[buffer(2...4)]]` of `fragment_Glass`. A `.bin` source stays a sampled field (r32Float 512² texture at slot 2).
- ShaderRenderer -> host : MTLTexture (rgba16Float, linear Display P3) or CAMetalDrawable
- ShaderRenderer -> OutputTransform -> encoder : MTLTexture (rgba16Float) -> destination texture (rgba16Unorm / 64RGBALE)

Across the three Lumen packages (frozen while this conversion runs):
- LumenEngine -> Lumen app : `ShaderRenderer` (API above), `SceneDocument.decode(json:)`, `RenderSize`, `JSONValue`, `LoopSpec`, `ColorWorkingSpace`
- LumenEngine -> LumenExport : `ShaderRenderer` (`setScene`, `setTime`, `render(to: .texture)`, `encode(to:in:)`, `commandQueue`, `mediaWarnings`, `assetDirectory`), `OutputTransform`, `OutputEncoding`, `SceneDocument`, `SceneNode`, `SceneTimeline`, `WorkingColor.linearSRGB(hex:)`, `JSONValue`
- Lumen/Libraries -> LumenEngine tests : scene files of every library in folder `ncbf`, found by `Fixtures.appScenes` (`SceneLibraryTests`, `TimelineTests`, `MaskTests`, `StepReuseTests`, `OutputTransformTests`); fixture copies in `Tests/LumenEngineTests/Fixtures` written by `scenelib fixtures`

## Tests
All engine tests: `swift test`. One file: `swift test --filter <ClassOrSuite>`.
- `ShaderRenderer`, `SceneComposer`, `UniformStore`, `MetalContext`, `OutputTransform` — `LumenEngineTests.swift` — `--filter LumenEngineTests`
- shader interface (names, `ShaderUniforms`, `[[buffer(1)]]`, `OutputParams`) — `ShaderInterfaceTests.swift` — `--filter ShaderInterfaceTests`
- `SceneDocument`, `SceneFiles` — `SceneFileTests.swift`; app library scenes — `SceneLibraryTests.swift`
- `SceneTimeline`, `TimelineEvaluator` — `TimelineTests.swift`
- `PipelineCache.prewarm`, `IRStep.pipelineKeys` — `PipelinePrewarmTests.swift` — `--filter PipelinePrewarmTests`
- ImageTexture `transform` scale and rotation in `fragment_Image` (`imageLayerUV`, p2), also under a timeline track — `ImageTransformTests.swift` — `--filter ImageTransformTests`
- `FragmentVariant`, lens variants and demand boxes (I-REN-14) — `FragmentVariantTests.swift` — `--filter FragmentVariantTests`
- `SceneComposer` pass rules — `StepReuseTests.swift` (also `releaseIdle`), `BloomTests.swift`, `GlassInteractionTests.swift`, `WipeTests.swift`, `TextTextureTests.swift`
- Text wrap `width` and `textTransform` — `TextLayoutTests.swift` (`swift test --filter TextLayoutTests`)
- Text edge shaping (web v5 `TEXT_EDGE_GAMMA`, `TextRaster.shapeCoverage`) — `TextEdgeShapingTests.swift` — `--filter TextEdgeShapingTests`
- web v5.0.1 look ports: ACES negative clamp (both paths), strided fixed blur (`BlurKit.fixedPassPlan`), Glass march secant step — `WebV5PortTests.swift` — `--filter WebV5PortTests`
- Scene `Fonts/` folder supplies any family, Text `fontWidth` sets the `wdth` axis (I-TXT-FONTS) — `FontCatalogTests.swift` (`swift test --filter FontCatalogTests`)
- `ShaderRenderer.encode(to:in:)` (I-REN-13) — `EncodeFrameTests.swift` — `--filter EncodeFrameTests`
- `CanvasCompositor` (I-REN-10) — `CanvasCompositorTests.swift` — `--filter CanvasCompositorTests`; `ShaderRenderer.updateScene` (I-REN-11) — `SceneUpdateTests.swift` — `--filter SceneUpdateTests`; the layout of `CompositeQuadUniforms` — `ShaderInterfaceTests`
- `MaskSpec`, `MaskCurves` — `MaskTests.swift`
- `MediaUploads` — `MediaUploadsTests.swift` — `--filter MediaUploadsTests`
- `MediaDecodeSize`, `MediaDiskCache`, shared decodes in `MediaByteCache` (I-REN-8, I-REN-9) — `MediaCacheTests.swift` — `--filter MediaCacheTests`
- load and frame times with pixel hashes of every library scene — `swift run -c release lumenctl bench ../LumenApp/Libraries/ncbf/ncbf-live` (one library directory) (compare the `hashes` of two runs; `Bench.swift`)
- alpha convention (I-REN-7) — `AlphaConventionTests.swift` — `--filter AlphaConventionTests`; soft cutout edges through photo, Group, `transform`, `opacity` and `wipe`, and premultiplied output of every component — `CutoutEdgeTests.swift` — `--filter CutoutEdgeTests`; the alpha rules in the shader source — `ShaderAlphaTests.swift` — `--filter ShaderAlphaTests`
- coordinates (I-REN-5) — `CoordinateTests.swift` — `--filter CoordinateTests`
- `SVGParser`, `SDFCompiler`, `SDFCache`, `ContourTracer` — `VectorSDFTests.swift`
- `VectorOutline`, `OutlineGrid`, `VectorShapeBuffers`, `outlineDistance` (including the `exactBand` contract on the CPU and the GPU) — `VectorOutlineTests.swift` — `--filter VectorOutlineTests`; Glass on an `.svg` source (routing, `shape.svgUrl`, bindings of both pipeline variants, agreement with the analytic circle and the sampled field, lower thirds) — `VectorGlassTests.swift` — `--filter VectorGlassTests`
- analogue video passes (`AnalogVideo`, `fragment_AnalogSignal`, `fragment_VHSTape`, `fragment_CRT`, `fragment_Dither`) — `AnalogVideoTests.swift` — `--filter AnalogVideoTests`
- component shaders through `ShaderRenderer` — `DistressFocusPeakTests.swift`, `FilmGrainLookTests.swift`, `GradientMapDefocusTests.swift`, `GradientMapWorkflowTests.swift`, `HalationWaveWarpTests.swift`, `InkFringeTests.swift`, `ParityBatchTests.swift`, `ShardGLRenderTests.swift`, `WarpTests.swift`
- `LensDistortion` native edge pull, tilt shift and edge colour split (`edgePull`, `edgePullBottom`, `edgeReach`, `edgeReachBottom`, `edgeWobble`, `edgeTiltShift`, `edgeTiltShiftBottom`, `edgeTiltShiftBottomFrom`, `edgeChroma`, `edgeChromaBottom`; `LensExtra` at `[[buffer(1)]]`, not in the web original) — `LensEdgePullTests.swift` — `--filter LensEdgePullTests`
- `OutputTransform`, `OutputEncoding`, glass edge coverage — `OutputTransformTests.swift` — `--filter OutputTransformTests`
- `lumenctl` — no test. Smoke check: `swift run lumenctl` prints the usage.
- verifiers — `./scripts/verify.sh` (includes `./scripts/api-check.sh`)

## External contracts
- Scene file format: schema v1 JSON, owned by the app (Lumen `REPO_MAP.md`).
- `.bin` SDF file (LE UInt16, 512²) — `SDFFile.swift`; `Resources/ShaderParameters.json` — component props.

## Structural constraints
- Metal only; per-target import allowlist (no AppKit, SwiftUI, or AVFoundation in `LumenEngine`) — reason: the engine runs in the app, `lumenctl`, `scenelib`, LumenExport, and tests. Verifier: `scripts/check-swift-structure.sh` (I-ENG-1).
- Build-time `default.metallib` only — reason: user rule (`CLAUDE.md`). Verifier: same script (I-ENG-2).
- The engine holds no scenes, libraries, or scene ids — reason: the app owns them (Blender-style host). Verifier: prose only (CAVEATS C6).
- Swift tools only, no Python — reason: user rule. Verifier: same script (I-ENG-3).
- Separate package, consumed by path by the app, LumenExport, and scenelib — reason: the user keeps the three projects separate.
