import Foundation
import LumenComponents
import LumenEdit
import LumenStore

public enum OutputFormat: String, Sendable, CaseIterable {
    case json
    case text
}

/// One command. The CLI and the MCP server both run from `CommandTable.all`, so they cannot drift (I-APP-CTL-1).
public struct Command: Sendable {
    /// The CLI name, dotted: `scene.edit`.
    public let name: String
    /// The MCP tool name: `lumen_edit_scene`.
    public let toolName: String
    /// What the command returns and when to use it. Written for an agent; it is the MCP tool description.
    public let summary: String
    /// One line of CLI usage.
    public let usage: String
    /// JSON Schema (an object schema) of the input.
    public let inputSchema: JSONValue
    /// MCP `readOnlyHint`: changes nothing.
    public let readOnly: Bool
    /// MCP `destructiveHint`: can lose data that `scene.undo` cannot bring back.
    public let destructive: Bool
    /// MCP `idempotentHint`: the same call twice has the effect of one.
    public let idempotent: Bool
    /// True for a command that has no MCP tool.
    public let cliOnly: Bool
    /// Builds the request from an input object that matches `inputSchema`.
    /// - Throws: `ControlFailure(.badRequest)` with a `fix` that names the bad field.
    public let decode: @Sendable (JSONValue) throws(ControlFailure) -> ControlRequest

    public init(name: String, toolName: String, summary: String, usage: String, inputSchema: JSONValue, readOnly: Bool, destructive: Bool, idempotent: Bool, cliOnly: Bool = false, decode: @escaping @Sendable (JSONValue) throws(ControlFailure) -> ControlRequest) {
        self.name = name
        self.toolName = toolName
        self.summary = summary
        self.usage = usage
        self.inputSchema = inputSchema
        self.readOnly = readOnly
        self.destructive = destructive
        self.idempotent = idempotent
        self.cliOnly = cliOnly
        self.decode = decode
    }
}

public enum CommandTable {
    /// Every command, in help order. Names and tool names are unique (I-APP-CTL-1).
    public static let all: [Command] = [
        Command(
            name: "status", toolName: "lumen_status",
            summary: "Reports whether the Lumen app is running, what its canvas shows now (`view`: a whole page, or one focused frame; `openScene` is the focused frame), the store path, the scene count, and the protocol and catalog versions. Call it first to learn what the tools can reach.",
            usage: "lumen status",
            inputSchema: Schema.object([:]),
            readOnly: true, destructive: false, idempotent: true,
            decode: Decoders.status
        ),
        Command(
            name: "scene.find", toolName: "lumen_find_scenes",
            summary: "Lists scenes that match a filter: library, category, kind, tag, words in the id, name or summary, or a component type in use. Returns summaries with each scene's ref, digest and size, and the total count. Use it to find the ref that the other tools need.",
            usage: "lumen scene.find [--library id] [--category id] [--kind still|timed|live|video] [--tag t] [--text words] [--usesComponent type] [--limit n] [--offset n]",
            inputSchema: Schema.object([
                "library": Schema.string("Library id."),
                "category": Schema.string("Category id inside the library."),
                "kind": Schema.choice(SceneMeta.Kind.allCases.map(\.rawValue), "Scene kind."),
                "tag": Schema.string("A tag the scene has."),
                "text": Schema.string("Words; each must be in the scene id, name, summary or a tag. Case-insensitive."),
                "usesComponent": Schema.string("A component type that the scene uses, such as Text."),
                "limit": Schema.integer("Most results, 1 to 500. Default 50.", minimum: 1, maximum: 500),
                "offset": Schema.integer("Results to skip, 0 or more. Default 0.", minimum: 0)
            ]),
            readOnly: true, destructive: false, idempotent: true,
            decode: Decoders.sceneFind
        ),
        Command(
            name: "scene.get", toolName: "lumen_get_scene",
            summary: "Returns the outline of one scene: canvas, markers, and the node list in draw order (id, type, parent, depth, a one-line summary, animated props), plus the scene `digest`. Every edit needs this digest as `expectedDigest`. Use detail=detailed to also get the props that differ from the defaults; use `under` and `depth` to read one part of a large scene. The node list is cut at `limit` (default 200, at most 2000), also with detail=detailed, whose nodes are large; when `truncated` is true, read the rest with `under` or `depth`. An unknown `under` fails with code notFound.",
            usage: "lumen scene.get --ref library/scene [--detail concise|detailed] [--under nodeId] [--depth n] [--limit n]",
            inputSchema: Schema.object([
                "ref": Schema.string("Scene address: library/scene."),
                "detail": Schema.choice(["concise", "detailed"], "How much each node carries. Default concise."),
                "under": Schema.string("Start at this node id."),
                "depth": Schema.integer("Deepest level below the start node, 0 or more.", minimum: 0),
                "limit": Schema.integer("Most nodes, 1 to 2000. Default 200, in concise and in detailed mode.", minimum: 1, maximum: 2000)
            ], required: ["ref"]),
            readOnly: true, destructive: false, idempotent: true,
            decode: Decoders.sceneGet
        ),
        Command(
            name: "scene.nodes", toolName: "lumen_get_nodes",
            summary: "Returns the full detail of named nodes: every prop the node can take with its spec, current value and whether it is set or animated, plus children, filters and tracks. Also returns the scene `digest` and the ids that no node has. Use it before you edit props of a node. At most 50 ids per call (duplicates are removed first); split a longer list.",
            usage: "lumen scene.nodes --ref library/scene --ids a,b",
            inputSchema: Schema.object([
                "ref": Schema.string("Scene address: library/scene."),
                "ids": Schema.array(Schema.string("A node id."), "Node ids. At most 50 distinct ids.", maxItems: 50)
            ], required: ["ref", "ids"]),
            readOnly: true, destructive: false, idempotent: true,
            decode: Decoders.sceneNodes
        ),
        Command(
            name: "components.describe", toolName: "lumen_describe_components",
            summary: "Returns the closed list of component types and props that a scene can use, with value kinds, defaults, allowed choices and help text. Omit `types` for all. Use it to learn what you can put in a setProps or addNode operation; an unknown type or prop makes the edit fail.",
            usage: "lumen components.describe [--types Text,Group]",
            inputSchema: Schema.object([
                "types": Schema.array(Schema.string("A component type."), "Only these component types. Omit it, or send [], for all.")
            ]),
            readOnly: true, destructive: false, idempotent: true,
            decode: Decoders.componentsDescribe
        ),
        Command(
            name: "scene.edit", toolName: "lumen_edit_scene",
            summary: "Applies a batch of typed operations to one scene. All operations apply or none do, as one undo step. Send the `digest` from scene.get as `expectedDigest`; if the scene changed, the call fails with code conflict and the current digest, and you must read the scene again. Set dryRun to check the batch and see its effect without storing it. The result states what is true: persisted (saved), live (shown on the open canvas), undoable (an undo step exists). At most 128 operations.",
            usage: "lumen scene.edit --json '{\"ref\":\"lib/scene\",\"label\":\"Retitle\",\"expectedDigest\":\"3fa9c01d7be24a60\",\"ops\":[{\"op\":\"setProps\",\"node\":\"title\",\"props\":{\"text\":\"Hi\"}}]}'",
            inputSchema: Schema.object([
                "ref": Schema.string("Scene address: library/scene."),
                "label": Schema.string("Name of the undo step. Not empty.", minLength: 1),
                "expectedDigest": Schema.string("The digest from your last read of the scene."),
                "ops": Schema.array(Schema.operation, "The operations, in apply order. 1 to 128.", minItems: 1, maxItems: 128),
                "dryRun": Schema.boolean("Check the batch and report the effect; store nothing. Default false.")
            ], required: ["ref", "label", "expectedDigest", "ops"]),
            readOnly: false, destructive: false, idempotent: false,
            decode: Decoders.sceneEdit
        ),
        Command(
            name: "scene.create", toolName: "lumen_create_scene",
            summary: "Creates a scene in a library and category, from a blank canvas, a copy of another scene, a linked copy of another scene, or a full document, and optionally applies operations to it. A linked copy (`from` {\"link\":\"library/scene\"}) keeps its own id and name and always shows the content of its source, also in another library; it takes no edit of its own and no `ops` (edit the source, or unlink the copy with lumen_organize_scenes). The new frame is the last frame of its page (the category); the grid of the page is computed again. Returns the new scene summary with its digest. Fails with code invalid when the id is in use.",
            usage: "lumen scene.create --json '{\"library\":\"l\",\"category\":\"c\",\"id\":\"new\",\"name\":\"New\",\"from\":{\"blank\":{\"width\":1920,\"height\":1080,\"kind\":\"still\"}}}'",
            inputSchema: Schema.object([
                "library": Schema.string("Library id."),
                "category": Schema.string("Category id."),
                "id": Schema.string("New scene id."),
                "name": Schema.string("Display name."),
                "from": Schema.object([:], description: "One of {\"blank\":{\"width\":n,\"height\":n,\"kind\":k}}, {\"duplicate\":\"library/scene\"}, {\"link\":\"library/scene\"} (a linked copy), {\"document\":{...}}."),
                "ops": Schema.array(Schema.operation, "Operations to apply before the first store, 0 to 128. The same operation objects as in lumen_edit_scene.", maxItems: 128)
            ], required: ["library", "category", "id", "name", "from"]),
            readOnly: false, destructive: false, idempotent: false,
            decode: Decoders.sceneCreate
        ),
        Command(
            name: "scene.open", toolName: "lumen_open_scene",
            summary: "Focuses the frame of this scene in the running Lumen app: the canvas shows that scene alone and it runs live, so that the person sees it and live edits appear on the canvas. To show a whole page, use page.show. Fails with code unavailable when the app is not running.",
            usage: "lumen scene.open --ref library/scene",
            inputSchema: Schema.object(["ref": Schema.string("Scene address: library/scene.")], required: ["ref"]),
            readOnly: false, destructive: false, idempotent: true,
            decode: Decoders.sceneOpen
        ),
        Command(
            name: "scene.render", toolName: "lumen_render_scene",
            summary: "Renders one frame of a scene to a PNG and returns it with its size and the scene digest. Uses the live canvas when the scene is open, else an offscreen render. Use it to check the result of an edit by eye.",
            usage: "lumen scene.render --ref library/scene [--time seconds] [--maxEdge n] [--out file.png]",
            inputSchema: Schema.object([
                "ref": Schema.string("Scene address: library/scene."),
                "time": Schema.number("Scene time in seconds, 0 or more. Default: the scene default time.", minimum: 0),
                "maxEdge": Schema.integer("Longer edge in pixels, 16 to 4096. Default 1024.", minimum: 16, maximum: 4096)
            ], required: ["ref"]),
            readOnly: true, destructive: false, idempotent: true,
            decode: Decoders.sceneRender
        ),
        Command(
            name: "scene.history", toolName: "lumen_scene_history",
            summary: "Lists the stored revisions of a scene, newest first: revision number, digest, label, author, date and operation count. Use a revision number with scene.undo to go back to it.",
            usage: "lumen scene.history --ref library/scene [--limit n]",
            inputSchema: Schema.object([
                "ref": Schema.string("Scene address: library/scene."),
                "limit": Schema.integer("Most revisions, 1 to 1000. Default 20.", minimum: 1, maximum: 1000)
            ], required: ["ref"]),
            readOnly: true, destructive: false, idempotent: true,
            decode: Decoders.sceneHistory
        ),
        Command(
            name: "scene.undo", toolName: "lumen_undo",
            summary: "Reverses the newest change to a scene as a new revision. With `revision`, makes the scene equal to that revision instead (see scene.history). Send the `digest` from your last read as `expectedDigest`; if the scene changed, the call fails with code conflict and the current digest. Returns the same report as scene.edit, with the new digest.",
            usage: "lumen scene.undo --ref library/scene --expectedDigest 3fa9c01d7be24a60 [--revision n]",
            inputSchema: Schema.object([
                "ref": Schema.string("Scene address: library/scene."),
                "expectedDigest": Schema.string("The digest from your last read of the scene (scene.get or the last edit report)."),
                "revision": Schema.integer("Go back to this revision, 1 or more. Omit to undo the newest change. At revision 1 an undo without `revision` fails with code invalid (nothing to undo).", minimum: 1)
            ], required: ["ref", "expectedDigest"]),
            readOnly: false, destructive: false, idempotent: false,
            decode: Decoders.sceneUndo
        ),
        Command(
            name: "scene.organize", toolName: "lumen_organize_scenes",
            summary: "Moves a scene to a category (at an index, or last), deletes it, or unlinks a linked copy. A delete removes the scene and its history and cannot be undone; the linked copies of a deleted scene keep their content as plain scenes. Unlink makes a linked copy a plain scene with its current content.",
            usage: "lumen scene.organize --action move|delete|unlink --ref|delete --ref library/scene [--category id] [--index n]",
            inputSchema: Schema.object([
                "action": Schema.choice(["move", "delete", "unlink"], "What to do."),
                "ref": Schema.string("Scene address: library/scene."),
                "category": Schema.string("Target category id. Required for move."),
                "index": Schema.integer("Place in the category, 0 or more. Default last.", minimum: 0)
            ], required: ["action", "ref"]),
            readOnly: false, destructive: true, idempotent: false,
            decode: Decoders.sceneOrganize
        ),
        Command(
            name: "page.get", toolName: "lumen_get_page",
            summary: "Reads a page: a category of a library, drawn as a canvas of frames. Each frame is a scene. The frames have an automatic grid: nothing stores a place and no command moves a frame. Returns the frames in scene order with their scene refs, names, kinds, rectangles (x, y, width, height in scene pixels, y down; the grid at the default view shape of 1.6:1), the page bounds and the page `digest` (it changes when a frame is added, removed, reordered or resized). The app draws its own grid, which follows the shape of its window. Send no `key` to list every page of every library (key, name, media, frameCount, digest) without frames; use it to find the key `library/category`.",
            usage: "lumen page.get [--key library/category]",
            inputSchema: Schema.object([
                "key": Schema.string("Page address: library/category. Omit it to list every page.")
            ]),
            readOnly: true, destructive: false, idempotent: true,
            decode: Decoders.pageGet
        ),
        Command(
            name: "page.show", toolName: "lumen_show_page",
            summary: "Shows a page in the running Lumen app with every frame fitted in the view, so that the person sees the whole page. To focus one frame, use scene.open. Fails with code unavailable when the app is not running, and with code notFound for an unknown page.",
            usage: "lumen page.show --key library/category",
            inputSchema: Schema.object(["key": Schema.string("Page address: library/category.")], required: ["key"]),
            readOnly: false, destructive: false, idempotent: true,
            decode: Decoders.pageShow
        ),
        Command(
            name: "page.render", toolName: "lumen_render_page",
            summary: "Renders a picture of a whole page: every frame in the automatic grid (the default view shape of 1.6:1) on a neutral background. Returns the PNG with its size and the page digest. The picture is the same with the app open or closed (an offscreen render). Use it to check a page by eye after you create, move or delete a scene.",
            usage: "lumen page.render --key library/category [--maxEdge n] [--out file.png]",
            inputSchema: Schema.object([
                "key": Schema.string("Page address: library/category."),
                "maxEdge": Schema.integer("Longer edge in pixels, 16 to 4096. Default 1024.", minimum: 16, maximum: 4096)
            ], required: ["key"]),
            readOnly: true, destructive: false, idempotent: true,
            decode: Decoders.pageRender
        ),
        Command(
            name: "library.import", toolName: "lumen_import_library",
            summary: "Imports a library directory of scene files into the store, or a folder directory (one with a folder.json): the folder and every library in it, one report for each library. Creates and updates scenes; reports counts and issues.",
            usage: "lumen library.import --path folder",
            inputSchema: Schema.object(["path": Schema.string("Library directory path, or folder directory path.")], required: ["path"]),
            readOnly: false, destructive: false, idempotent: true, cliOnly: true,
            decode: Decoders.libraryImport
        ),
        Command(
            name: "library.export", toolName: "lumen_export_library",
            summary: "Writes a library from the store to a folder of scene files. Returns the paths written.",
            usage: "lumen library.export --id library --path folder",
            inputSchema: Schema.object([
                "id": Schema.string("Library id."),
                "path": Schema.string("Target folder path."),
                "canonical": Schema.boolean("Write every scene with the canonical encoder; a verification export that changes no store row. Default false.")
            ], required: ["id", "path"]),
            readOnly: false, destructive: false, idempotent: true, cliOnly: true,
            decode: Decoders.libraryExport
        ),
        Command(
            name: "library.status", toolName: "lumen_library_status",
            summary: "Lists the libraries with their scene counts and the folder that holds each, and the folders. With `id` and `path`, lists the differences between a library in the store and its folder of files.",
            usage: "lumen library.status [--id library --path folder]",
            inputSchema: Schema.object([
                "id": Schema.string("Library id."),
                "path": Schema.string("Library folder path.")
            ]),
            readOnly: true, destructive: false, idempotent: true, cliOnly: true,
            decode: Decoders.libraryStatus
        ),
        Command(
            name: "folder.set", toolName: "lumen_set_folder",
            summary: "Sets a folder of design files: creates it, or replaces the name, summary, symbol and order of an existing one. A folder only groups libraries; it is not part of a scene address or a page key.",
            usage: "lumen folder.set --id folder --name \"Name\" [--summary text] [--symbol sf.symbol] [--order n]",
            inputSchema: Schema.object([
                "id": Schema.string("Folder id: lowercase letters, digits and `-`."),
                "name": Schema.string("The name the sidebar shows."),
                "summary": Schema.string("One line about the folder."),
                "symbol": Schema.string("An SF Symbols name."),
                "order": Schema.integer("Sidebar position: lower comes first.")
            ], required: ["id", "name"]),
            readOnly: false, destructive: false, idempotent: true, cliOnly: true,
            decode: Decoders.folderSet
        ),
        Command(
            name: "folder.delete", toolName: "lumen_delete_folder",
            summary: "Deletes a folder of design files. It fails while a library is in the folder; move each library out first with library.organize --action setFolder.",
            usage: "lumen folder.delete --id folder",
            inputSchema: Schema.object(["id": Schema.string("Folder id.")], required: ["id"]),
            readOnly: false, destructive: true, idempotent: false, cliOnly: true,
            decode: Decoders.folderDelete
        ),
        Command(
            name: "folder.export", toolName: "lumen_export_folder",
            summary: "Writes the folder.json of a folder to a directory. Returns the paths written. The libraries of the folder are exported one by one with library.export into <directory>/<library id>.",
            usage: "lumen folder.export --id folder --path directory",
            inputSchema: Schema.object([
                "id": Schema.string("Folder id."),
                "path": Schema.string("The directory that will hold folder.json.")
            ], required: ["id", "path"]),
            readOnly: false, destructive: false, idempotent: true, cliOnly: true,
            decode: Decoders.folderExport
        ),
        Command(
            name: "library.create", toolName: "lumen_create_library",
            summary: "Creates an empty library (a design file), optionally in a folder. `path` is the directory of the library: it sets where its asset folder is. The library has no page until a page moves into it with library.organize.",
            usage: "lumen library.create --id library --name \"Name\" [--folder folder] [--summary text] [--symbol sf.symbol] [--order n] --path library-directory",
            inputSchema: Schema.object([
                "id": Schema.string("Library id: lowercase letters, digits and `-`. Use it as the name of the directory."),
                "name": Schema.string("The name the sidebar shows."),
                "folder": Schema.string("Folder id. Omit it for a library with no folder."),
                "summary": Schema.string("One line about the library."),
                "symbol": Schema.string("An SF Symbols name."),
                "order": Schema.integer("Sidebar position: lower comes first."),
                "path": Schema.string("The directory of the library, such as Libraries/ncbf/ncbf-brand.")
            ], required: ["id", "name", "path"]),
            readOnly: false, destructive: false, idempotent: false, cliOnly: true,
            decode: Decoders.libraryCreate
        ),
        Command(
            name: "library.organize", toolName: "lumen_organize_library",
            summary: "Reorganizes design files. movePage moves a page and all its scenes to another library (scene refs change from old/scene to new/scene; the asset files stay and are moved by hand). deletePage removes a page and every scene of it and cannot be undone. delete removes an empty library. setFolder puts a library in a folder, or out of every folder when `folder` is omitted.",
            usage: "lumen library.organize --action movePage --page library/category --to library [--index n] | --action deletePage --page library/category | --action delete --id library | --action setFolder --id library [--folder folder]",
            inputSchema: Schema.object([
                "action": Schema.choice(["movePage", "deletePage", "delete", "setFolder"], "What to do."),
                "page": Schema.string("Page address: library/category. For movePage and deletePage."),
                "to": Schema.string("Target library id. For movePage."),
                "index": Schema.integer("Place among the pages of the target, 0 or more. Default last. For movePage.", minimum: 0),
                "id": Schema.string("Library id. For delete and setFolder."),
                "folder": Schema.string("Folder id. For setFolder; omit it to take the library out of its folder.")
            ], required: ["action"]),
            readOnly: false, destructive: true, idempotent: false, cliOnly: true,
            decode: Decoders.libraryOrganize
        )
    ]

    /// The command with this CLI name, or nil.
    public static func command(named name: String) -> Command? {
        all.first { $0.name == name }
    }

    /// Formats a response for stdout or a tool result.
    /// - Ensures: `.json` is one JSON document of the response with sorted keys; `.text` is a short
    ///   human-readable form; `.image` and `.pageImage` never put the PNG bytes in the text (it names size and digest).
    public static func render(_ response: ControlResponse, format: OutputFormat) -> String {
        switch format {
        case .json: ResponseJSON.string(of: response)
        case .text: ResponseTextForm.string(of: response)
        }
    }
}

/// Builders for the JSON Schema values of the table.
enum Schema {
    /// The case names of `SceneOp`, in declaration order. The wire value of the `op` key.
    static let operationNames = [
        "setProps", "removeProps", "addNode", "removeNode", "moveNode", "renameNode",
        "setTrack", "setMarkers", "setCanvas", "setMeta", "setExport", "setAudio", "setAssets"
    ]

    /// One `SceneOp` as an agent writes it: ONE flat object with an `op` key, plus the keys of that op. The keys are
    /// optional in the schema because they depend on `op`; each description says for which ops it is required.
    static let operation: JSONValue = object([
        "op": choice(operationNames, "Which operation. Required. The other keys depend on it."),
        "node": any("A string (a node id) for setProps, removeProps, removeNode, moveNode and renameNode. For addNode an OBJECT: the node to add with its subtree, {\"type\":\"Text\",\"id\":\"x\",\"props\":{...},\"children\":[...]}. Required for all of them."),
        "props": object([:], description: "setProps: prop name -> value. Props that are not named keep their value."),
        "names": array(string("A prop name."), "removeProps: the props to remove, so the engine default applies."),
        "parent": string("addNode, moveNode: the node id of the parent. Required for both."),
        "index": integer("addNode, moveNode: the place in the parent's children (addNode with asFilter: in its filters). Omit to put it last. For moveNode it counts after the node is taken out."),
        "asFilter": boolean("addNode: add the node as a filter of the parent, not as a child. Default false."),
        "to": string("renameNode: the new node id. Required."),
        "target": string("setTrack: the animated prop, `<node id>.<prop>[.<field>]`, such as title.opacity. Required."),
        "track": object([:], description: "setTrack: {\"target\":\"title.opacity\",\"keys\":[{\"t\":0,\"v\":0},{\"t\":1,\"v\":1}]}. Omit or null to remove the track."),
        "markers": array(object([:], description: "A marker: {\"name\":\"in\",\"t\":0}."), "setMarkers: the new markers. [] removes them. Required for setMarkers."),
        "canvas": object([:], description: "setCanvas: the whole canvas block {\"width\":n,\"height\":n,\"durationSeconds\":n}. Required for setCanvas."),
        "meta": object([:], description: "setMeta: the whole meta block {\"name\":...,\"summary\":...,\"kind\":...,\"tags\":[...]}. Required for setMeta."),
        "export": object([:], description: "setExport: the whole export block. Required for setExport."),
        "audio": object([:], description: "setAudio: the audio block {\"file\":\"a.wav\"}. Omit or null to clear the audio."),
        "assets": object([:], description: "setAssets: the whole assets block {\"photos\":{},\"fonts\":{},\"sdf\":{},\"folder\":\"scene-id\"}. Required for setAssets. `folder` is the id of the scene whose asset folder this scene uses.")
    ], required: ["op"], description: "One operation: {\"op\":\"setProps\",\"node\":\"title\",\"props\":{\"text\":\"Hi\"}}.")

    static func object(_ properties: [String: JSONValue], required: [String] = [], description: String? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        if let description { schema["description"] = .string(description) }
        return .object(schema)
    }

    /// A value of any JSON type, described in words (a key whose type depends on another key).
    static func any(_ description: String) -> JSONValue {
        .object(["description": .string(description)])
    }

    static func string(_ description: String, minLength: Int? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("string"), "description": .string(description)]
        if let minLength { schema["minLength"] = .number(Double(minLength)) }
        return .object(schema)
    }

    static func integer(_ description: String, minimum: Int? = nil, maximum: Int? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("integer"), "description": .string(description)]
        if let minimum { schema["minimum"] = .number(Double(minimum)) }
        if let maximum { schema["maximum"] = .number(Double(maximum)) }
        return .object(schema)
    }

    static func number(_ description: String, minimum: Double? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("number"), "description": .string(description)]
        if let minimum { schema["minimum"] = .number(minimum) }
        return .object(schema)
    }

    static func boolean(_ description: String) -> JSONValue {
        .object(["type": .string("boolean"), "description": .string(description)])
    }

    static func choice(_ values: [String], _ description: String) -> JSONValue {
        .object(["type": .string("string"), "enum": .array(values.map { .string($0) }), "description": .string(description)])
    }

    static func array(_ items: JSONValue, _ description: String, minItems: Int? = nil, maxItems: Int? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": .string("array"), "items": items, "description": .string(description)]
        if let minItems { schema["minItems"] = .number(Double(minItems)) }
        if let maxItems { schema["maxItems"] = .number(Double(maxItems)) }
        return .object(schema)
    }
}
