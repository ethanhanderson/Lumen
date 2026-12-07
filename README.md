# Lumen

Lumen is a macOS app for motion graphics and stills that a Metal engine renders in real time.

| Folder | Content |
|---|---|
| [`LumenApp`](LumenApp) | The SwiftUI app, the scene store and agent tools (`Packages/LumenKit`), the scene library tool (`Tools/SceneLibrary`), and the scene libraries (`Libraries`). |
| [`LumenEngine`](LumenEngine) | The Metal rendering engine, a Swift package. |
| [`LumenExport`](LumenExport) | The export engine for stills and video, a Swift package. |

Each folder has a `REPO_MAP.md` (structure, data flow, tests), an `INVARIANTS.md` (rules) and a `CAVEATS.md` (known gaps).

## Build

The projects need macOS 27 and Xcode 27.

```bash
./scripts/verify.sh
```

The root `verify.sh` runs the verifier of each project. To build or test one project:

```bash
cd LumenApp && xcodebuild -project Lumen.xcodeproj -scheme Lumen -configuration Debug build
```

```bash
swift test --package-path LumenEngine
```

```bash
swift test --package-path LumenExport
```

The fonts in `LumenApp/Libraries` have the SIL Open Font License; each font folder holds its licence file.
