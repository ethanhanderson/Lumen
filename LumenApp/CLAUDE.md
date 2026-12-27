# LumenApp

The macOS SwiftUI app, bundle ID `org.ncbf.Lumen`. Scene file formats: `Schemas/`. Paths here are relative to `LumenApp/`.

## Build and test

- Build: `xcodebuild -project Lumen.xcodeproj -scheme Lumen -configuration Debug build`, or the Xcode plugin's tools. For
  those, call `XcodeOpenWorkspace` with the absolute `.xcodeproj` path first and pass on its `workspaceIdentifier`.
  `RunProject` does not stop earlier runs.
- Package tests: `swift test --package-path Packages/LumenKit` and `swift test --package-path Tools/SceneLibrary`.
- `./scripts/launch-time.sh` measures the launch budget (I-APP-RUN-3). Use it when a change touches launch.
- Edit `project.xcproj` as text only when the Xcode tools can't make the change. Then run
  `xcprojformatter --update Lumen.xcodeproj` and open the workspace again.

## Scenes and libraries

- The scene database is the source of truth (I-APP-DB-3). Read and change scenes with the `lumen` tools (skill `lumen-scenes`),
  not by editing `*.lumen.json` files, which are exports of it. New scenes and overlays start in the store too, with one page
  for each sermon.
- `Libraries/` is the seed of the database and its form in git. After scene edits, write it with
  `lumen library.export --id <library> --path Libraries/<folder>/<library>` before you commit.
- `scenelib` generates the Examples library and the lower thirds. To change those scenes, change their table in
  `Tools/SceneLibrary/Sources/SceneLibraryKit/`, run the command, run `lumen library.import --path Libraries/<folder>/<library>`
  and read its conflict list, then run `swift run --package-path Tools/SceneLibrary scenelib check`.
- The store of `org.ncbf.Lumen` holds Ethan's real work. Give a test copy of the app another bundle identifier and its own
  `LUMEN_STORE` folder, and never point a test at the real store.
