# REPO_MAP

LumenEngine is the native Metal renderer behind the Lumen app. It replaces the web `shaders` runtime for three jobs: live preview, stills, and video.
The web library is the visual reference. The engine matches it first, then beats it on quality and speed; each native difference is deliberate.
The engine holds no scenes. A host passes one scene file (or document) and that scene's asset folder.

Toolchain: Swift tools 6.4, macOS 27 (Metal 4.1 shaders), Metal only, warnings as errors. Language mode: Swift 6 for every target.

## Capabilities
- **renderer API** — `Sources/LumenEngine/` — target `LumenEngine` — the public surface that hosts call.
  - `ShaderRenderer.swift` — `final class ShaderRenderer { init(device:); setScene(_:) / setScene(json:) / updateScene(json:) / setScene(contentsOf:assetDirectory:); setTime(_:); advanceTime(by:); render(to: RenderDestination); renderFrame(to:delta:); renderOffscreen(size:); setParameter(_:value:nodeID:); beginLoop(_:); renderNextLoopFrame(); readLinearPixels(from:); assetDirectory; mediaWarnings; waitsForMedia; lastFrameReady; sourceImageMaxEdge; warmupMoments; resetFrameReuse(); releaseIdle(); setAudioAnalysis(_:); audioAnalysis; appliesSceneToneMap; static componentCatalog, listShaders(), listParameters(shader:), preloadSceneMedia(document:assetDirectory:), preloadSceneMedia(document:assetDirectory:renderSize:) }`, `enum RenderDestination`
- **canvas compositor** — `Sources/LumenEngine/CanvasCompositor.swift` — quads of cached frames onto one target in one render pass (I-REN-10).
  - `struct CompositeQuad` (`texture`, `rect`, `opacity`, `placeholder`, `outlineWidth`, `outlineColor`), `final class CanvasCompositor { init(device:); draw(_:background:to:) (pipelines for `bgra8Unorm_srgb` and `rgba16Float` built in `init`; a texture of another device is `.scene`); makeFrameTexture(width:height:mipmapped:); generateMipmaps(for:) }`; shader entries `vertexCompositeQuad`, `fragmentCompositeQuad` (`CompositeQuadUniforms`, I-SHADER-5); `PipelineCache.pipeline(entry:format:blend:vertexEntry:)`
- **scene model** — `Sources/LumenEngine/Scene/` — schema v1 decode, timeline, component registry.
  - `SceneDocument.swift` — `struct SceneDocument { static decode(json:); audio }`, `SceneNode`, `SceneMeta` (`Kind` has `video`), `SceneAudio`, `CanvasSpec`, `SceneAssets`, `ExportBlock`, `ExportToggle`, `enum JSONValue`, `RenderSize`, `ColorWorkingSpace`, `WorkingColor`
  - `Timeline.swift` — `SceneTimeline` (`markers`), `TimelineMarker`, `TimelineTrack` (`audio`), `TimelineKey` (`Ease`: `bezier`, `back`, `spring`; `bezier` handles), `TimelineWave`, `TimelineAudioDrive`, `enum TimelineEvaluator` (`evaluate(_:at:audio:)`, `value(of:at:audio:)`)
  - `AudioAnalysis.swift` — `struct AudioAnalysis` (host-computed levels and bands; `frame(at:)`, `encoded()`, `init(data:)`), `struct AudioFrame`. The engine does not decode audio (I-ENG-1).
  - `ComponentRegistry.swift` — `enum ComponentRegistry` (32 records), `ComponentRecord`, `ComponentStatus`, `DrawKind`
  - `ShaderCatalog.swift` — `ShaderParameter`, `LoopSpec`, `RenderedLoopFrame`; data in `Resources/ShaderParameters.json`
  - `SceneFiles.swift`, `TextSpec.swift`, `FontCatalog.swift`, `GeneratedPorts.swift`
- **composition** — `Sources/LumenEngine/Composition/` — scene graph to pass list (IR). Any node takes a keyframeable `enabled` switch (I-CMP-ENABLED).
  - `SceneComposer.swift` — `enum SceneComposer { compose(_:appliesToneMap:) throws -> CompositionIR; withAudio(_:analysis:time:) }` (private `validate` checks pass reads; the `wipe` prop adds one `fragment_LinearWipe` step, I-CMP-WIPE), `enum IRStep` (7 kinds), `DrawCall`, `BlurCall`, `BloomCall`, `BloomChainCall`, `InkFieldCall`, `HaloFieldCall`, `MediaJob`
- **GPU execution** — `Sources/LumenEngine/Metal/` — runs the IR on Metal.
  - `MetalContext.swift` — `final class MetalContext { shared(device:); library; pipelines; rttPixelFormat = .rgba16Float; previewPixelFormat = .bgra8Unorm_srgb }`, `enum LumenEngineError`
  - `PassExecutor.swift` — `final class PassExecutor`, `enum BindSlot`, `struct FragmentResources` (the only bind path)
  - `MediaUploads.swift` — `final class MediaUploads: Sendable { start(_:_:) -> Bool; uploadBytes(...); uploadMipped(...) }` — the only executor state that leaves the render thread (I-REN-6)
  - `MediaDecodeSize.swift` — `enum MediaDecodeSize { maxEdge(requested:canvasLongEdge:) }` (I-REN-8); `MediaDiskCache.swift` — `enum MediaDiskCache { contentHash(of:stamp:); name(contentHash:settings:kind:); read(_:bytesPerPixel:); write(_:width:height:payload:); configure(directory:disabled:); flush() }` (decoded photos and shape fields in `~/Library/Caches/Lumen/Media`, I-REN-9)
  - `PipelineCache.swift`, `TexturePool.swift`, `MediaByteCache.swift`, `MediaTextureCache.swift`, `BlurKit.swift`, `TextRaster.swift`, `PixelOps.swift`, `FrameReadback.swift`
  - `SimulationHistory.swift` — ping-pong history buffers; no `kernelHistory_<Name>` exists yet, so no state advances
- **uniforms** — `Sources/LumenEngine/Uniforms/UniformStore.swift` — `enum UniformStore { layout(_:); pack(_:); shaderFields }`, `struct NodeUniforms { pack(time:viewport:pixelScale:) }`, `enum FieldType`
- **output transform** — `Sources/LumenEngine/Output/OutputTransform.swift` — `final class OutputTransform { encode(source:destination:encoding:frameIndex:commandBuffer:) }`, `struct OutputEncoding` (`Transfer`, `Gamut`, `ToneMap`, `Alpha`)
- **masks** — `Sources/LumenEngine/Mask/` — `MaskSpec`, `MaskGeometry`, `MaskCurves`, `BannerMask`
- **vector and SDF** — `Sources/LumenEngine/Vector/` — SVG and PDF paths to signed distance fields.
  - `SVGParser.swift`, `PDFPathExtractor.swift`, `VectorShape.swift` (`VectorShape`, `VectorSource`, `VectorError`), `ContourTracer.swift`
  - `SDFCompiler.swift` — `final class SDFCompiler`, `SDFCompileOptions` (`.webCompatible`), `SDFField`, `enum EngineShaderLibrary`
  - `SDFFile.swift` — `enum SDFFile` (`.bin` read and write), `final class SDFCache`
- **shaders** — `Sources/LumenEngine/Shaders.metal`, `Shaders/Core/Output.metal`, `Shaders/Core/VectorSDF.metal` — compiled at build time into `default.metallib`. See "Shader interface" below.
- **CLI** — `Sources/lumenctl/main.swift` — executable `lumenctl` (`live`, `sdf`, `catalog`, `scenes <library folder>`, `bench <library folder>`, `bench-diff <dump a> <dump b>`), `struct Arguments`, `enum LibraryFolder`. Stills and video: `lumenexport` in LumenExport.
- **reference tools** — `Tools/ReferenceRender/` — web reference render and image compare (run from `CLAUDE.md`).

## Shared types
- `SceneDocument` (schema v1) is the engine's decoder of the scene format that the app owns. The app has its own `LumenComponents.SceneDocument` (CAVEATS C5).
- `IRStep` and `DrawCall` — every pass, whatever the component.
- `FragmentResources` and `BindSlot` — every fullscreen draw binds through them.

## Shader interface (Swift ↔ Metal)
- Alpha (I-REN-7): every layer is premultiplied. The "Alpha" block at the top of `Shaders.metal` (`layer2d`, `field4`, `Premul`, `Straight`, `sampleLayer*`, `readLayer`, `writeLayer`, `toStraight`, `toPremul`, `scaleLayer`, `overLayer`, `mixLayer`, `clearLayer`) is the only path to a layer.
- Fullscreen fragments: `vertexFullscreen` + `fragment_<Name>`; `[[buffer(0)]]` `ShaderUniforms` (112 bytes, `UniformStore.shaderFields`); optional `[[buffer(1)]]` run of `float4` (`FragmentResources.extended`); `[[texture(n)]]` the pass reads in order; `[[sampler(0)]]` linear clamp. Slots: `BindSlot`.
- Compute: `kernelGaussianHorizontal`, `kernelGaussianVertical`, `kernelClearTexture`, bloom and ink kernels; `output_transform` with `OutputParams` = `OutputTransform.Params`; `vectorsdf_distance` with `VectorSDFParams` = `SDFCompiler.Params`.
- Entry names are string literals in Swift. `ShaderInterfaceTests` checks names and layouts against the compiled library (I-SHADER-1 to 4).
- The Metal language version follows the deployment target (SwiftPM passes no `-std` flag): macOS 26 → Metal 4.0, macOS 27 → 4.1. `.macOS(.v27)` needs tools 6.4.

## Data flow
Inside the package:
- SceneDocument -> SceneComposer : SceneDocument + evaluated props at time t (TimelineEvaluator)
- SceneComposer -> PassExecutor : CompositionIR ([IRStep]); `withAudio` patches each `AudioSpectrum` extended block with the bands of `AudioAnalysis.frame(at: time)` on the frame's copy (I-AUD-1)
- Host -> ShaderRenderer : `AudioAnalysis` (`setAudioAnalysis`); TimelineEvaluator reads it for audio-driven tracks
- UniformStore / NodeUniforms -> PassExecutor : Data (ShaderUniforms bytes), [SIMD4<Float>] (extended block)
- PassExecutor -> Metal : MTLRenderPipelineState per (entry, pixel format, blend) from PipelineCache
- Vector -> MediaByteCache : SDFField (r32Float 512²) from `.svg` at scene load
- ShaderRenderer -> host : MTLTexture (rgba16Float, linear Display P3) or CAMetalDrawable
- ShaderRenderer -> OutputTransform -> encoder : MTLTexture (rgba16Float) -> destination texture (rgba16Unorm / 64RGBALE)

Across the three Lumen packages (frozen while this conversion runs):
- LumenEngine -> Lumen app : `ShaderRenderer` (API above), `SceneDocument.decode(json:)`, `RenderSize`, `JSONValue`, `LoopSpec`, `ColorWorkingSpace`
- LumenEngine -> LumenExport : `ShaderRenderer` (`setScene`, `setTime`, `render(to: .texture)`, `mediaWarnings`, `assetDirectory`), `OutputTransform`, `OutputEncoding`, `SceneDocument`, `SceneNode`, `SceneTimeline`, `WorkingColor.linearSRGB(hex:)`, `JSONValue`
- Lumen/Libraries -> LumenEngine tests : scene files of every library in folder `ncbf`, found by `Fixtures.appScenes` (`SceneLibraryTests`, `TimelineTests`, `MaskTests`, `StepReuseTests`, `OutputTransformTests`); fixture copies in `Tests/LumenEngineTests/Fixtures` written by `scenelib fixtures`

## Tests
All engine tests: `swift test`. One file: `swift test --filter <ClassOrSuite>`.
- `ShaderRenderer`, `SceneComposer`, `UniformStore`, `MetalContext`, `OutputTransform` — `LumenEngineTests.swift` — `--filter LumenEngineTests`
- shader interface (names, `ShaderUniforms`, `[[buffer(1)]]`, `OutputParams`) — `ShaderInterfaceTests.swift` — `--filter ShaderInterfaceTests`
- `SceneDocument`, `SceneFiles` — `SceneFileTests.swift`; app library scenes — `SceneLibraryTests.swift`
- `SceneTimeline`, `TimelineEvaluator` — `TimelineTests.swift`
- `SceneComposer` pass rules — `StepReuseTests.swift` (also `releaseIdle`), `BloomTests.swift`, `GlassInteractionTests.swift`, `WipeTests.swift`, `TextTextureTests.swift`
- Text wrap `width` and `textTransform` — `TextLayoutTests.swift` (`swift test --filter TextLayoutTests`)
- Scene `Fonts/` folder supplies any family, Text `fontWidth` sets the `wdth` axis (I-TXT-FONTS) — `FontCatalogTests.swift` (`swift test --filter FontCatalogTests`)
- `CanvasCompositor` (I-REN-10) — `CanvasCompositorTests.swift` — `--filter CanvasCompositorTests`; `ShaderRenderer.updateScene` (I-REN-11) — `SceneUpdateTests.swift` — `--filter SceneUpdateTests`; the layout of `CompositeQuadUniforms` — `ShaderInterfaceTests`
- `MaskSpec`, `MaskCurves` — `MaskTests.swift`
- `MediaUploads` — `MediaUploadsTests.swift` — `--filter MediaUploadsTests`
- `MediaDecodeSize`, `MediaDiskCache`, shared decodes in `MediaByteCache` (I-REN-8, I-REN-9) — `MediaCacheTests.swift` — `--filter MediaCacheTests`
- load and frame times with pixel hashes of every library scene — `swift run -c release lumenctl bench ../LumenApp/Libraries/ncbf/ncbf-live` (one library directory) (compare the `hashes` of two runs; `Bench.swift`)
- alpha convention (I-REN-7) — `AlphaConventionTests.swift` — `--filter AlphaConventionTests`; soft cutout edges through photo, Group, `transform`, `opacity` and `wipe`, and premultiplied output of every component — `CutoutEdgeTests.swift` — `--filter CutoutEdgeTests`; the alpha rules in the shader source — `ShaderAlphaTests.swift` — `--filter ShaderAlphaTests`
- coordinates (I-REN-5) — `CoordinateTests.swift` — `--filter CoordinateTests`
- `SVGParser`, `SDFCompiler`, `SDFCache`, `ContourTracer` — `VectorSDFTests.swift`
- component shaders through `ShaderRenderer` — `DistressFocusPeakTests.swift`, `FilmGrainLookTests.swift`, `GradientMapDefocusTests.swift`, `GradientMapWorkflowTests.swift`, `HalationWaveWarpTests.swift`, `InkFringeTests.swift`, `ParityBatchTests.swift`, `ShardGLRenderTests.swift`, `WarpTests.swift`
- `OutputTransform`, `OutputEncoding`, glass edge coverage — `OutputTransformTests.swift` — `--filter OutputTransformTests`
- `lumenctl` — no test. Smoke check: `swift run lumenctl` prints the usage.
- verifiers — `./scripts/verify.sh`

## External contracts
- Scene file format: schema v1 JSON, owned by the app (Lumen `REPO_MAP.md`).
- `.bin` SDF file (LE UInt16, 512²) — `SDFFile.swift`; `Resources/ShaderParameters.json` — component props.

## Structural constraints
- Metal only; per-target import allowlist (no AppKit, SwiftUI, or AVFoundation in `LumenEngine`) — reason: the engine runs in the app, `lumenctl`, `scenelib`, LumenExport, and tests. Verifier: `scripts/check-swift-structure.sh` (I-ENG-1).
- Build-time `default.metallib` only — reason: user rule (`CLAUDE.md`). Verifier: same script (I-ENG-2).
- The engine holds no scenes, libraries, or scene ids — reason: the app owns them (Blender-style host). Verifier: prose only (CAVEATS C6).
- Swift tools only, no Python — reason: user rule. Verifier: same script (I-ENG-3).
- Separate package, consumed by path by the app, LumenExport, and scenelib — reason: the user keeps the three projects separate.
