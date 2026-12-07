# LumenEngine

Swift package: the Metal rendering engine for the Lumen app (`../LumenApp`). Do not copy engine sources into the app.
Paths and commands in this file are relative to `LumenEngine/`.

Structure, the public API, the shader interface, data flow and the test map: `REPO_MAP.md`. Rules that span modules:
`INVARIANTS.md`. Open gaps: `CAVEATS.md`. The scene file format belongs to the app: `../LumenApp/Schemas/scene.v1.schema.json`.

## Build, test, verify

- Build: `swift build`. Test: `swift test`. One suite: `swift test --filter <ClassOrSuite>`.
- Verifiers: `./scripts/verify.sh` (build with warnings as errors, structure rules, erosion, public API, stub count).
- Run the CLI: `swift run lumenctl` (prints the usage).
- Xcode builds the package through the Lumen project. Use the Xcode plugin's MCP tools for Xcode-side builds.
- Tests read fixture copies in `Tests/LumenEngineTests/Fixtures` and some live app scenes. If a fixture scene changed, run
  `swift run --package-path ../LumenApp/Tools/SceneLibrary scenelib fixtures`, then `swift test`.

## Public API

The app, LumenExport and `scenelib` build against the public API. `./scripts/api-check.sh` compares it with
`api/LumenEngine.json` and fails on a breaking change. For an intended change, run `./scripts/api-check.sh --update`,
commit the new baseline with the change, update `REPO_MAP.md`, and tell the user.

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
