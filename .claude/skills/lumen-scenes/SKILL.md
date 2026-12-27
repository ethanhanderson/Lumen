---
name: lumen-scenes
description: Read, create and change Lumen scenes through the `lumen` CLI or the `lumen` MCP tools, with live updates in the running Lumen app. Use when the user asks for a new scene, a change to a scene or one of its components (text, colour, photo, effect, timing), a list of the components in a scene, a render of a scene, or to undo a scene change. Use it instead of reading or editing `*.lumen.json` files.
---

# Lumen scenes

The scene database is the source of truth, and the tools read and write it. The `*.lumen.json` files are exports for git, so they can be out of date.

Two front ends run the same commands:
- MCP tools `lumen_*` (server `lumen` in `.mcp.json`).
- CLI: `LumenApp/Packages/LumenKit/.build/release/lumen <command>` (paths from the repository root). Build it with `swift build -c release --package-path LumenApp/Packages/LumenKit --product lumen`.

If the Lumen app runs, the tools talk to it and each edit shows on the canvas at once (`live: true`). If the app is closed, the tools open the database themselves (`live: false`).

## Where scenes live

- Make each new scene in the app's store from its first version: `scene.create`, then `scene.edit`. Do not design in loose scene files, a scratch store, a generator script or an image editor and bring the result in later.
- PNG, JPEG, video and `Libraries/` files are exports of the store. Change the scene first, then export again.
- One page for each sermon. Edit it in place: `scene.history` keeps the older versions. To compare looks, use a temporary duplicate and delete it when the choice is made. Do not leave a second page.
- Overlays such as livestream callouts are scenes too, on the page of their sermon. `scene.render` always gives an opaque picture. For a transparent PNG, export from the app with alpha, or run `library.export`, then `lumenexport still --scene <exported file> --assets <library>/assets/<folder> --out <file.png> --color sRGB --alpha`.

## Keep it tidy

- Scenes have undo (`scene.history`) and git, so most work needs no backup. Back up the store only before a risky or bulk change.
- Keep at most one store backup, beside the store, named `Store-backup-<date>-delete-when-replaced`. When you make a new one and it passes its check, remove the old one.
- At the end of each job, remove what you made along the way: scratch files, test renders, comparison sheets, temporary duplicates and rejected drafts. Do not keep them in case someone wants them.

## Procedure for a change

1. Find the scene: `scene.find` (`--text`, `--library`, `--category`, `--kind`, `--usesComponent`). The result gives `ref` (`<library>/<scene id>`).
2. Read the outline: `scene.get --ref <ref>`. Keep the `digest`. Each node has `id`, `type`, `parent`, and a `summary` (the text of a Text, the file of an ImageTexture, the colour of a SolidColor).
3. Read the nodes you will change: `scene.nodes --ref <ref> --ids a,b`. Each prop has its `spec` (kinds, default, help), its `value`, and `isAnimated`.
4. Send all the operations in one edit, so that the change is one undo step: `scene.edit` with `expectedDigest` from step 2, a short `label` (the undo name), and `ops`.
5. Read the result. `persisted` means the database has the change. `live` means the app canvas shows it. Keep the new `digest` for the next edit.
6. Look at the result: `scene.render --ref <ref> --maxEdge 960 --out <file.png>`, then look at the PNG and fix what doesn't look right.

Exit code 4 or failure code `conflict` means the scene changed after you read it. Do step 2 again, then send the edit again. Each failure has a `fix` line that says what to do.

## Operations (`ops`)

```json
{"op":"setProps",    "node":"title", "props":{"text":"Hi","fontSize":0.12}}
{"op":"removeProps", "node":"title", "names":["letterSpacing"]}
{"op":"addNode",     "parent":"card", "index":0, "node":{"id":"new-id","type":"Text","props":{}}, "asFilter":false}
{"op":"removeNode",  "node":"card"}
{"op":"moveNode",    "node":"label", "parent":"root", "index":0}
{"op":"renameNode",  "node":"title", "to":"headline"}
{"op":"setTrack",    "target":"title.opacity", "track":{"target":"title.opacity","keys":[{"t":0,"v":0},{"t":1,"v":1}]}}
{"op":"setMarkers",  "markers":[{"name":"in","t":0}]}
{"op":"setCanvas",   "canvas":{"width":1920,"height":1080,"fps":30,"durationSeconds":8}}
{"op":"setMeta",     "meta":{"name":"Welcome","kind":"timed","tags":[]}}
{"op":"setExport",   "export":{"video":{"hide":["node-id"]}}}
{"op":"setAudio",    "audio":null}
```

Rules:
- An edit applies whole or not at all. One edit is one undo step. At most 128 operations.
- Each node id is unique in its scene and has no `.`. Use lowercase words with `-`.
- A node `type` and each prop must be in the catalog: `components.describe --types Text,Glass`.
- A scene with origin `generated` is built by a `scenelib` table. The edit result warns you. Change the table in `LumenApp/Tools/SceneLibrary/Sources/SceneLibraryKit/` for a lasting change.

## Pages and frames

A folder groups design files (`library.status` lists them). A library is a design file. A category is a page. A scene is a frame on its page (scene pixels, `y` down). The frames have an automatic grid: nothing stores a place, and no command moves a frame. The app draws the grid in the shape of its window; `page.get` and `page.render` use a 1.6:1 shape. The app shows one page with all its frames; a focused frame runs live.

- List the pages: `page.get` (no key). Read one page: `page.get --key ncbf-live/live`. It gives each frame (`ref`, `name`, `rect`, `sceneDigest`) and the page `digest`.
- See the whole page: `page.render --key ncbf-live/live --maxEdge 1600 --out <file.png>`, then read the PNG.
- Show a page in the app: `page.show --key ncbf-sermons/covers`. Focus one frame: `scene.open --ref <ref>`.
- A new scene is the last frame of its page. An edit to a frame of the shown page is live, also when the frame is not focused.

## Other commands

- New scene: `scene.create` (from `blank`, a `duplicate` of another scene, or a full `document`, with optional `ops`). To make a variant, duplicate the nearest scene and edit it.
- Linked copy: `scene.create` with `from: {"link": "library/scene"}` makes a copy (on another page or in another library) that always shows its source. A copy takes no edit of its own: edit the source, or end the link with `scene.organize --action unlink`. `scene.get` and `page.get` show `link` on a copy.
- Show a scene to the user: `scene.open --ref <ref>`.
- History and undo: `scene.history`, `scene.undo --ref <ref> --expectedDigest <digest>`.
- Move or delete: `scene.organize`.
- Folders and design files (CLI only): `library.status` lists the libraries with their folder, and the folders. `folder.set --id <id> --name <name> [--summary --symbol --order]`, `folder.delete --id <id>`, `folder.export --id <id> --path <dir>`, `library.create --id <id> --name <name> [--folder <id> ...] --path <library dir>`. `library.organize --action movePage --page <lib/cat> --to <library> [--index n]` moves a page with all its scenes (scene refs change to `<new library>/<scene>`; move the asset folders on disk by hand). `--action deletePage --page <lib/cat>` (cannot be undone), `--action delete --id <library>` (an empty library), `--action setFolder --id <library> [--folder <id>]`. A folder is never part of a scene ref or a page key.
- Health: `lumen doctor`, `lumen status`. Live events: `lumen watch`.
- Files for git: `library.export --id ncbf-live --path LumenApp/Libraries/ncbf/ncbf-live` writes only the files that changed (`folder.export --id ncbf --path LumenApp/Libraries/ncbf` writes the `folder.json`). `library.import --path LumenApp/Libraries/ncbf/ncbf-live` brings file changes (for example from `scenelib`) into the database and lists conflicts. Given a folder directory with a `folder.json`, it imports the folder and every library in it.

## Test copies

A test build of the app must use another bundle identifier and `LUMEN_STORE=<short folder>`. Then give the CLI the same `LUMEN_STORE`. The user's store holds real work, so never point a test at it.
