# LumenExport

Export package for the Lumen app and the LumenEngine Metal package. It depends on `LumenEngine` by path and
does not touch the engine's own `LumenEngineExport` target (CPU readback and the deprecated writer adaptor).

- `StillExporter`: one frame as a 16-bit Display P3 PNG, atomic write.
- `VideoExporter`: ProRes 422 HQ (default), ProRes 4444 or HEVC 10-bit in a `.mov`, 16-bit RGBA from the GPU straight into
  the encoder's pixel buffers. Frames render in order, up to `framesInFlight` ahead of the encoder, and are appended in
  order with `AVAssetWriter.inputPixelBufferReceiver` (the current API; the adaptor is deprecated).
- `LoopAnalyzer`: the loop length of a scene and whether it closes. `.loop` exports refuse scenes that cannot repeat
  (a countdown clock, a wave that does not complete whole turns, a keyframe track that ends on another value, animated
  grain) and loops that are not a whole number of frames.
- `SeamVerifier`: decodes the finished file and checks the container (frame count, exact presentation times, size, color
  tags) and the seam between the last frame and the first.
- `lumenexport` CLI: `still`, `video`, `plan`, `verify`.

```
swift build -c release
.build/release/lumenexport still --scene ../LumenApp/Libraries/ncbf/ncbf-brand/categories/social/scenes/youtube.lumen.json --assets ../LumenApp/Libraries/ncbf/ncbf-brand/assets/youtube --out social.png --width 1920 --height 1080
.build/release/lumenexport video --scene ../LumenApp/Libraries/ncbf/ncbf-live/categories/live/scenes/welcome.lumen.json --assets ../LumenApp/Libraries/ncbf/ncbf-live/assets/welcome --out welcome.mov          # one full loop, 1080p30
.build/release/lumenexport verify --file welcome.mov --frames 1260
```

Frame `i` shows scene time `i / fps` (integer timescale: 30 fps is 1000 per frame in 30000), and a loop of `N` frames
shows times 0 … (N-1)/fps, so the frame after the last is the first. `REPO_MAP.md` and `INVARIANTS.md` hold the structure and the rules.
