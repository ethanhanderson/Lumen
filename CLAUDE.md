# Lumen repository

One repository with three projects, each in a root folder:

- `LumenApp/` — the macOS SwiftUI app (Xcode project `Lumen.xcodeproj`), its packages, tools and scene libraries.
- `LumenEngine/` — the Metal rendering engine (Swift package).
- `LumenExport/` — the export engine for stills and video (Swift package).

The app and the export package depend on the engine by relative path (`../LumenEngine`). Keep the three folder names.

Each project has its own `REPO_MAP.md`, `INVARIANTS.md` and `CAVEATS.md`. The commands and paths in those files, and in the
project instructions below, are relative to the folder of the project. Run them from that folder.

The `lumen` MCP server (`.mcp.json`) and the skill `lumen-scenes` (`.claude/skills/`) are at the repository root. From the root,
the CLI is `LumenApp/Packages/LumenKit/.build/release/lumen`.

## Verify

- `./scripts/verify.sh` at the root runs the verifier of each project (`<project>/scripts/verify.sh`).
- Before you finish a change, run the verifier of each project you changed, and the tests that `## Tests` of its
  `REPO_MAP.md` maps to the changed files. Report a failure with its output.

## Rules for every project

- Keep the skeleton true: update `REPO_MAP.md`, `INVARIANTS.md` and `CAVEATS.md` in the same change that changes a module,
  a public symbol, a rule, a file format or a test file. Do not write prose design docs, specs or status logs.
- `CAVEATS.md` lists only open gaps. When a gap closes, delete its entry. Do not record history, removed features,
  measurements or "checked by hand" notes there: git history and the commit message hold them.
- Write tools in Swift and call the engine API in-process. Do not add Python (or other non-Swift) scripts that read or
  write scenes or drive the rendering or export engines.
- A one-time fix-up (a migration, a bulk rewrite) runs from the scratchpad. Do not commit it as a tool command or a script.
- Do not edit `.build/` or `xcuserdata/`.
- Each build folder adds a `Lumen.app` that Spotlight and Launch Services list, and each checkout (a worktree or a clone)
  gets its own DerivedData folder. Xcode on this Mac keeps DerivedData in `~/Library/Developer/Xcode/DerivedData.noindex`
  (`IDECustomDerivedDataLocation`), so Spotlight skips those builds. A build folder that you name (`-derivedDataPath`)
  must also end in `.noindex`. When a task ends, unregister each app of a build folder that you named or of a checkout
  that you remove with `lsregister -u`, and delete the folder (`LumenApp/scripts/launch-time.sh` shows how).
- The copy of Lumen that the user opens is `~/Applications/Lumen.app` (LumenApp I-APP-RUN-4). After a change to the app,
  the engine or the bundled libraries, run `LumenApp/scripts/install-app.sh` from `LumenApp/` before you finish. It
  replaces the copy whole and removes every other Launch Services record of `org.ncbf.Lumen`.

## Apple platforms and frameworks

Do not rely on your own knowledge of Apple APIs, Swift, SwiftUI, Metal, AppKit, AVFoundation or any other Apple framework.
Look up the current answer first.

1. Load the Xcode-managed skills that match the task (plugin `xcode-integration`; `xcrun agent plugin path --plugin-format claude`
   shows the folder). Most relevant: `swiftui-specialist`, `swiftui-whats-new-27`, `device-interaction`, `xctrace`,
   `modernize-tests`, `audit-xcode-security-settings`. There is no Metal skill, so use steps 2 to 3 for Metal APIs.
2. Search Apple's documentation with the Xcode plugin's `DocumentationSearch`. Pass the framework name in `frameworks`.
3. Read the exact page as markdown with `sosumi` `fetchAppleDocumentation`. If that fails, use WebFetch on the same
   `developer.apple.com` page.
4. Base code and API choices on what the skill and documentation say. If the docs do not cover it, say so. Do not guess.
5. Name the skill or doc page you used in your final message.

@LumenApp/CLAUDE.md
@LumenEngine/CLAUDE.md
@LumenExport/CLAUDE.md
