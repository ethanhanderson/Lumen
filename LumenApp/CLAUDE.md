# LumenApp

macOS SwiftUI app, the front end for the LumenEngine Metal renderer. The app, project, schemes, folders and bundle ID
(`org.ncbf.Lumen`) all use the name Lumen. App icon: `Lumen/AppIcon.icon` (Icon Composer file).

Structure, data flow and the test map: `REPO_MAP.md`. Rules that span modules: `INVARIANTS.md`. Open gaps: `CAVEATS.md`.
Scene file formats: `Schemas/`. Paths and commands in this file are relative to `LumenApp/`.

## Build, test, verify

- Build: `xcodebuild -project Lumen.xcodeproj -scheme Lumen -configuration Debug build`
- Verifiers: `./scripts/verify.sh` (build, structure rules, erosion, stub count).
- Package tests: `swift test --package-path Packages/LumenKit` and `swift test --package-path Tools/SceneLibrary`.
- Launch budget (I-APP-RUN-3): `./scripts/launch-time.sh`.
- Xcode: use the Xcode plugin's MCP tools (`BuildProject`, `RunProject`, `RunAllTests`, `GetBuildLog`, `GetConsoleOutput`).
  Open the project first with `XcodeOpenWorkspace` and `path` set to the absolute `.xcodeproj` path. Pass the returned
  `workspaceIdentifier` to the other calls. `RunProject` does not stop earlier runs.
- Edit `project.xcproj` as text only when the Xcode tools have no tool for the change. Then run
  `xcprojformatter --update Lumen.xcodeproj` and open the workspace again.

## Scenes and libraries

- The scene database is the source of truth (I-APP-DB-3). Read and change scenes with the `lumen` tools (skill
  `lumen-scenes`). Do not read or edit `*.lumen.json` files by hand.
- `Libraries/` is the seed of the database and its form in git. Only two tools write it:
  `lumen library.export --id <library> --path Libraries/<folder>/<library>` (after scene edits, before a commit) and
  `scenelib` (the generated scenes). After `scenelib` writes files, run
  `lumen library.import --path Libraries/<folder>/<library>` and read the conflict list.
- Do not edit the scenes that `scenelib` builds (Examples and the lower thirds): change the table in
  `Tools/SceneLibrary/Sources/SceneLibraryKit/` and run the command. Then run
  `swift run --package-path Tools/SceneLibrary scenelib check`.
- A test copy of the app uses another bundle identifier and its own `LUMEN_STORE` folder. Never point a test at the store
  of `org.ncbf.Lumen`.
