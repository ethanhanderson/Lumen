# Lumen

macOS SwiftUI app, the front end for the LumenEngine Metal renderer. The app, project, schemes, folders and bundle ID (`org.ncbf.Lumen`) all use the name Lumen. App icon: `Lumen/AppIcon.icon` (Icon Composer file).

Structure, data flow, and the test map: `REPO_MAP.md`. Rules that span modules: `INVARIANTS.md`. Known gaps and proposals: `CAVEATS.md`. Scene file formats: `Schemas/`.
This folder (`LumenApp/`) is one of three projects in the repository. Related packages: `../LumenEngine` (engine) and `../LumenExport` (export engine). Each has its own `REPO_MAP.md`. All paths and commands in this file are relative to `LumenApp/`.

## Build, test, verify

- Build: `xcodebuild -project Lumen.xcodeproj -scheme Lumen -configuration Debug build`
- Verifiers: `./scripts/verify.sh` (build, structure rules, erosion, stub count).
- Tests: look up the changed files in `## Tests` of `REPO_MAP.md` and run those commands. The package tests: `swift test --package-path Packages/LumenKit`.
- Xcode: use the Xcode plugin's MCP tools (`BuildProject`, `RunProject`, `RunAllTests`, `GetBuildLog`, `GetConsoleOutput`). Open the project first with `XcodeOpenWorkspace` and `path` set to the absolute `.xcodeproj` path. Pass the returned `workspaceIdentifier` to the other calls. `RunProject` does not stop earlier runs.
- Simulator: not applicable. This is a macOS app.

## Apple platforms and frameworks

Do not rely on your own knowledge of Apple APIs, Swift, SwiftUI, Metal, AppKit, or any other Apple framework. Look up the current answer first.

1. Load the Xcode-managed skills that match the task. The `xcode@claude-plugins-official` plugin provides them (`xcrun agent plugin path --plugin-format claude` shows the folder). Most relevant: `swiftui-specialist`, `swiftui-whats-new-27`, `device-interaction`, `xctrace`, `modernize-tests`, `audit-xcode-security-settings`. There is no Metal skill, so use steps 2 to 3 for Metal APIs.
2. Search Apple's documentation with the Xcode plugin's `DocumentationSearch`. Pass the framework name in `frameworks`.
3. Read the exact page as markdown with `sosumi` `fetchAppleDocumentation`. If that fails, use WebFetch on the same `developer.apple.com` page.
4. Base code and API choices on what the skill and documentation say. If the docs do not cover it, say so. Do not guess.
5. Name the skill or doc page you used in your final message.

## Rules

- Edit `project.xcproj` as text only when the Xcode tools have no tool for the change (the project runs headless). Then run `xcprojformatter --update Lumen.xcodeproj` and open the workspace again.
- Do not edit `xcuserdata/`.
- After each change, run `./scripts/verify.sh` and the mapped tests. Report failures with the log.
- Keep the skeleton true: update `REPO_MAP.md`, `INVARIANTS.md`, `CAVEATS.md`, and `Schemas/` in the same change that changes a module, a public symbol, a rule, a file format, or a test file. Do not write prose design docs or specs.
- The scene database is the source of truth (I-APP-DB-3). Read and change scenes with the `lumen` tools (skill `lumen-scenes`, MCP server `lumen` in `../.mcp.json`, CLI `Packages/LumenKit/.build/release/lumen`). Do not read or edit `*.lumen.json` files by hand.
- `Libraries/` is the seed of the database and its form in git. Only two tools write it: `lumen library.export --id <library> --path Libraries/<folder>/<library>` (after scene edits, before a commit) and `scenelib` (the generated scenes). After `scenelib` writes files, run `lumen library.import --path Libraries/<folder>/<library>` and read the conflict list.
- Do not edit the scenes that `scenelib` builds (Examples and the lower thirds): change the table in `Tools/SceneLibrary/Sources/SceneLibraryKit/` and run the command. After that, run `swift run --package-path Tools/SceneLibrary scenelib check`.
- A test copy of the app uses another bundle identifier and its own `LUMEN_STORE` folder. Never point a test at the store of `org.ncbf.Lumen`.
- Do not add Python (or other non-Swift) scripts that read or write scenes, or that drive the rendering or export engines. Write tools in Swift and call the engine API in-process.
