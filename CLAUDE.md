# Lumen repository

One repository with three projects, each in a root folder:

- `LumenApp/` — the macOS SwiftUI app (Xcode project `Lumen.xcodeproj`), its packages, tools and scene libraries.
- `LumenEngine/` — the Metal rendering engine (Swift package).
- `LumenExport/` — the export engine for stills and video (Swift package).

The app and the export package depend on the engine by relative path (`../LumenEngine`). Keep the three folder names.

Each project has its own `REPO_MAP.md`, `INVARIANTS.md` and `CAVEATS.md`. The commands and paths in those files, and in the
instructions below, are relative to the folder of the project. Run them from that folder, for example
`cd LumenApp && ./scripts/verify.sh`.

The `lumen` MCP server (`.mcp.json`) and the skill `lumen-scenes` (`.claude/skills/`) are at the repository root. From the root,
the CLI is `LumenApp/Packages/LumenKit/.build/release/lumen`.

@LumenApp/CLAUDE.md
@LumenEngine/CLAUDE.md
