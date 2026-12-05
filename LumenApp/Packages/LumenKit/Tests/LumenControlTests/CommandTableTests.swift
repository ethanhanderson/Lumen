import Foundation
import LumenComponents
import Testing
@testable import LumenControl
@testable import LumenStore

@Suite("CommandTable")
struct CommandTableTests {
    @Test("I-APP-CTL-1: command names and tool names are unique")
    func namesAreUnique() {
        let names = CommandTable.all.map(\.name)
        let tools = CommandTable.all.map(\.toolName)
        #expect(Set(names).count == names.count)
        #expect(Set(tools).count == tools.count)
        #expect(names.count == 23)
        #expect(CommandTable.all.filter { !$0.cliOnly }.count == 15)
    }

    @Test("I-APP-CTL-1: every MCP command has an object input schema whose required keys are properties")
    func inputSchemasAreObjects() {
        for command in CommandTable.all where !command.cliOnly {
            guard case .object(let schema) = command.inputSchema,
                  schema["type"] == .string("object"),
                  case .object(let properties)? = schema["properties"]
            else {
                Issue.record("\(command.name): inputSchema is not an object schema")
                continue
            }
            if case .array(let required)? = schema["required"] {
                for key in required.compactMap(\.string) {
                    #expect(properties[key] != nil, "\(command.name): required key \(key) is not a property")
                }
            }
        }
    }

    @Test("command(named:) finds a command and returns nil for an unknown name")
    func lookup() {
        #expect(CommandTable.command(named: "scene.edit")?.toolName == "lumen_edit_scene")
        #expect(CommandTable.command(named: "scene.nothing") == nil)
    }

    @Test("scene.undo requires a digest and a ref")
    func undoRequiresTheDigest() throws {
        let command = try #require(CommandTable.command(named: "scene.undo"))
        guard case .object(let schema) = command.inputSchema, case .array(let required)? = schema["required"] else {
            Issue.record("no required keys")
            return
        }
        #expect(Set(required.compactMap(\.string)) == ["ref", "expectedDigest"])
    }

    @Test("scene.edit and scene.create describe an operation as one flat object with a required `op` enum")
    func operationSchemaHasTheOpDiscriminator() throws {
        let names = ["setProps", "removeProps", "addNode", "removeNode", "moveNode", "renameNode",
                     "setTrack", "setMarkers", "setCanvas", "setMeta", "setExport", "setAudio", "setAssets"]
        for name in ["scene.edit", "scene.create"] {
            let command = try #require(CommandTable.command(named: name))
            guard case .object(let schema) = command.inputSchema,
                  case .object(let properties)? = schema["properties"],
                  case .object(let ops)? = properties["ops"],
                  case .object(let item)? = ops["items"],
                  case .object(let itemProperties)? = item["properties"],
                  case .object(let op)? = itemProperties["op"],
                  case .array(let values)? = op["enum"]
            else {
                Issue.record("\(name): ops items have no `op` enum")
                continue
            }
            #expect(values.compactMap(\.string) == names)
            #expect(item["required"] == .array([.string("op")]))
        }
    }

    @Test("decode: scene.get builds a getScene request; a missing ref is a badRequest")
    func decodeSceneGet() throws {
        let command = try #require(CommandTable.command(named: "scene.get"))
        let request = try command.decode(.object(["ref": .string("lib/poster")]))
        guard case .getScene(let ref, _, _, _, _) = request else {
            Issue.record("expected getScene")
            return
        }
        #expect(ref == SceneRef(library: "lib", scene: "poster"))
        #expect(throws: ControlFailure.self) { try command.decode(.object([:])) }
    }
}
