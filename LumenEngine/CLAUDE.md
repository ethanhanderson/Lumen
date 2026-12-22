# LumenEngine

Swift package: the Metal rendering engine for `../LumenApp`. The app uses it as a package and holds no copy of the sources. The
scene file format belongs to the app: `../LumenApp/Schemas/scene.v1.schema.json`. Paths here are relative to `LumenEngine/`.

- Build: `swift build`. Test: `swift test --filter <ClassOrSuite>`, or `swift test` for all.
- CLI: `swift run lumenctl` prints the usage.
- Tests read fixture copies in `Tests/LumenEngineTests/Fixtures` and some live app scenes. After a fixture scene changes, run
  `swift run --package-path ../LumenApp/Tools/SceneLibrary scenelib fixtures`.

## Public API

The app, LumenExport and `scenelib` build against the public API. `./scripts/api-check.sh` compares it with
`api/LumenEngine.json` and fails on a breaking change. For an intended change, run `./scripts/api-check.sh --update`,
commit the new baseline with the change, update `REPO_MAP.md`, and tell the user.

## Relation to the web library

Match the look of the web `shaders` library, not its implementation: build each shader for Metal on a desktop Mac. The engine
fixes some web artifacts on purpose (photo edge streaks, small-canvas grain, lens ring and halo, drop-shadow copies). Do not
bring them back for parity.

## Web reference renderer

The visual reference is the web `shaders` library (`https://github.com/shader-effects-inc/shaders`).
`Tools/ReferenceRender/reference.sh` fetches it into a temporary folder, renders the reference picture, renders the same
scene with Metal, and prints the difference. Do not keep a local copy of the library.

```bash
Tools/ReferenceRender/reference.sh shader --metal <scene.lumen.json> --metal-args "--width 256 --height 256" -- --shader Glass --time 1 --size 256
```

```bash
Tools/ReferenceRender/reference.sh scene --metal <scene.lumen.json> --metal-args "--width 1920 --height 1080" -- --scene <scene.lumen.json> --width 1920 --height 1080 --frames 6 --tone aces
```

Run the script with no arguments for all the options (`--keep <dir>` keeps the two pictures, `TAG=v4.0.5` pins a version).
If the `toneMapping` patch does not apply to a new library version, the script stops: check `presetRenderer.ts` by hand.
