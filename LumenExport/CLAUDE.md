# LumenExport

Swift package: the export engine for stills and video (`StillExporter`, `VideoExporter`, the `lumenexport` CLI). It depends on
`../LumenEngine` by path. Paths here are relative to `LumenExport/`.

- Build: `swift build`. Test: `swift test`. CLI: `swift run lumenexport` prints the usage.
- Some tests render live library scenes from `../LumenApp/Libraries`, so a scene edit there can fail a test here.
