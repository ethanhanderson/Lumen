# LumenExport

Swift package: the export engine for stills and video (`StillExporter`, `VideoExporter`, the `lumenexport` CLI). It
depends on `../LumenEngine` by path. Paths and commands in this file are relative to `LumenExport/`.

Structure, data flow and the test map: `REPO_MAP.md`. Rules: `INVARIANTS.md`. Open gaps: `CAVEATS.md`.

- Build: `swift build`. Test: `swift test`. Verifiers: `./scripts/verify.sh`.
- Run the CLI: `swift run lumenexport` (prints the usage).
- Some tests render live library scenes from `../LumenApp/Libraries`. A scene edit there can fail a test here.
