# Lumen repository

Lumen is a macOS app that designs and renders motion graphics and stills for a church. Three projects share this repository:

- `LumenApp/`: the SwiftUI app (`Lumen.xcodeproj`), its packages, tools and scene libraries.
- `LumenEngine/`: the Metal rendering engine (Swift package).
- `LumenExport/`: the export engine for stills and video (Swift package).

The app and the export package depend on the engine by relative path (`../LumenEngine`), so the folder names matter. Commands
and paths inside a project's docs are relative to that project's folder.

Read a project's `CLAUDE.md` before you work in it. Beside it are `REPO_MAP.md` (structure, data flow, test map),
`INVARIANTS.md` (rules that span modules) and `CAVEATS.md` (open gaps). These three describe the code as it is now, so update
them in the change that makes them wrong. History, closed gaps and measurements go in commit messages.

## Working here

- Test what you changed: the suites that `## Tests` in the project's `REPO_MAP.md` maps to the changed files. Run the verifier
  of each changed project once at the end (`<project>/scripts/verify.sh`, or `./scripts/verify.sh` at the root for all three).
  For a bug that is hard to reproduce, or a risky change such as a scene migration, check as much as you need to.
- Do what was asked. If you notice other work worth doing, list it at the end.
- Write tools in Swift and call the engine API in-process, so that they use the same scene code as the app. Python scripts that
  read or write scenes, or that drive rendering, are not wanted. Run a one-time fix-up from outside the repository.
- This project targets macOS 27, and its SDK is newer than much of what you know. For an API that is new or that you are unsure
  of, look it up: the Xcode plugin's skills and `DocumentationSearch`, or `sosumi` `fetchAppleDocumentation`. There is no
  Metal skill, so go to the docs for Metal. If the docs don't settle it, say so.
- Ethan opens Lumen from `~/Applications/Lumen.app`. After a change to the app, the engine or the bundled libraries, run
  `./scripts/install-app.sh` in `LumenApp/` so that this copy matches the code (I-APP-RUN-4).
- Any other build of `Lumen.app` can show up as a second Lumen in Spotlight. End the name of a `-derivedDataPath` folder in
  `.noindex`, and when you finish with such a folder or an extra checkout, unregister its app with `lsregister -u` and delete
  the folder (`LumenApp/scripts/launch-time.sh` shows how).
