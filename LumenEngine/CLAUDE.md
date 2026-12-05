# LumenEngine

Local Swift package: the Metal rendering engine for the Lumen app (`../LumenApp`). Do not copy engine sources into the app.

Structure, the public API, the shader interface, data flow, and the test map: `REPO_MAP.md`. Rules that span modules: `INVARIANTS.md`. Known gaps and proposals: `CAVEATS.md`.
The scene file format belongs to the app: `../LumenApp/Schemas/scene.v1.schema.json`.

## Build, test, verify

- Build: `swift build`. Test: `swift test`. One suite: `swift test --filter <ClassOrSuite>`.
- Verifiers: `./scripts/verify.sh` (build with warnings as errors, structure rules, erosion, public API against the snapshot, stub count).
- Before you finish a change, look up the changed files in `## Tests` of `REPO_MAP.md` and run those tests.
- Run the CLI: `swift run lumenctl`.
- Xcode builds the package through the Lumen project. Use the Xcode plugin's MCP tools for Xcode-side builds.
- Tests read fixture copies in `Tests/LumenEngineTests/Fixtures` and some live app scenes. If a fixture scene changed, run `swift run --package-path ../LumenApp/Tools/SceneLibrary scenelib fixtures`, then `swift test`.

## Web reference renderer (shaders source from GitHub)

The visual reference is the web `shaders` library. Read its source from GitHub. Do not keep a local copy.

- Repo: `https://github.com/shader-effects-inc/shaders`. The script below uses the newest `v*` tag. To pin a version, set `TAG`, for example `TAG=v4.0.5`.
- Run the whole block in one Bash call. Its `trap` deletes the temp folder `$W` when the call ends.
- Write every PNG and tool binary into `$W`. Run the Metal render and the compare step in the same call.
- Needs `git`, `pnpm`, `npm`, `bun`, `node`, the Xcode toolchain (`swift`, `swiftc`), and Google Chrome.
- The `toneMapping` patch (`patch-preset.swift`) sets `presetRenderer.ts` to forward `toneMapping`. If the patch does not apply, it exits with status 1 and the block stops. Then check the file by hand.

```bash
set -euo pipefail
W=$(mktemp -d "${TMPDIR:-/tmp}/shader-ref.XXXXXX")
trap 'rm -rf "$W"' EXIT
REPO=https://github.com/shader-effects-inc/shaders.git
TAG=$(git ls-remote --tags --refs "$REPO" 'v*' | sed 's#.*refs/tags/##' | sort -V | tail -1)
git clone --quiet --depth 1 --branch "$TAG" "$REPO" "$W/lib"
(cd "$W/lib" && pnpm install --config.engine-strict=false)
R="$(git rev-parse --show-toplevel)/LumenEngine/Tools/ReferenceRender"
swift "$R/patch-preset.swift" "$W/lib/packages/core/src/presetRenderer.ts"
(cd "$W/lib/packages/core" && pnpm run build)
cd "$W"
npm init -y >/dev/null && npm i puppeteer-core >/dev/null
cp "$R/render.mjs" "$R/render-scene.mjs" "$W/"
sed "s#LIB#$W/lib#g" "$R/entry.js" > entry.js
bun build entry.js --target browser --outfile bundle.js
node render.mjs --shader Glass --time 1 --size 256 --out "$W/ref.png"
# Metal render: `swift run --package-path ../LumenExport lumenexport still --scene ../LumenApp/Libraries/<folder>/<library>/categories/<category>/scenes/<id>.lumen.json --out "$W/metal.png"` (the asset folder is found from the library).
swiftc -O "$R/compare.swift" -o "$W/compare"
"$W/compare" "$W/ref.png" "$W/metal.png"
```

Replace `--shader Glass` and the other arguments with the scene you need. `render.mjs` takes `--props` and `--scene`. For a whole scene with settle frames and tone mapping, use `render-scene.mjs` with `--width`, `--height`, `--frames 6`, and `--tone aces`. Both need `--out`.

## Apple platforms and frameworks

Do not rely on your own knowledge of Metal, Swift, MetalKit, CoreGraphics, AVFoundation, CoreVideo, or any other Apple framework. Look up the current answer first.

1. Load the Xcode-managed skills that match the task (plugin `xcode-integration`; `xcrun agent plugin path --plugin-format claude` shows the folder). Most relevant: `xctrace`, `device-interaction`, `modernize-tests`, `audit-xcode-security-settings`, `swiftui-whats-new-27`. There is no Metal skill, so use steps 2 to 3 for Metal APIs.
2. Search Apple's documentation with the Xcode plugin's `DocumentationSearch`. Pass the framework name in `frameworks`.
3. Read the exact page as markdown with `sosumi` `fetchAppleDocumentation`. If that fails, use WebFetch on the same `developer.apple.com` page.
4. Base code and API choices on what the skill and documentation say. If the docs do not cover it, say so. Do not guess.
5. Name the skill or doc page you used in your final message.

## Rules

- Do not edit `.build/` or `xcuserdata/`.
- After each change, run `./scripts/verify.sh` and the mapped tests. Report any failure with its output.
- A change to the public API is a skeleton change: the app, LumenExport, and `scenelib` use it. Update `REPO_MAP.md` and tell the user; `verify.sh` fails on a breaking change.
- Keep the skeleton true: update `REPO_MAP.md`, `INVARIANTS.md`, and `CAVEATS.md` in the same change that changes a module, a public symbol, a shader interface, a rule, or a test file. Do not write prose design docs or status logs.
- The app library JSON files are the source of truth for scenes. The engine holds no scenes, libraries, or scene ids.
