import Foundation
import LumenControl

/// The first sentence of a command summary, for the help list.
func firstSentence(_ text: String) -> String {
    guard let end = text.range(of: ". ") else { return text }
    return String(text[..<end.lowerBound]) + "."
}

func helpText() -> String {
    let width = (CommandTable.all.map(\.name.count).max() ?? 0) + 2
    var lines = ["lumen: read and edit Lumen scenes.", "", "Usage: lumen <command> [--json '<input object>'] [--<key> <value> ...] [--format json|text]", "", "Commands:"]
    for command in CommandTable.all {
        let pad = String(repeating: " ", count: width - command.name.count)
        lines.append("  \(command.name)\(pad)\(firstSentence(command.summary))")
    }
    lines += [
        "",
        "Other:",
        "  watch   Print one JSON event per line when a scene changes.",
        "  doctor  Check the store, the socket, the app and the catalog.",
        "  catalog export <path>  Write the engine component catalog to a file.",
        "  catalog check <path>   Exit 1 when the file differs from the engine catalog.",
        "  mcp     Run the MCP server on stdio.",
        "  help    Print this list.",
        "",
        "Exit codes: 0 ok, 1 other failure, 2 bad request, 3 not found, 4 conflict, 5 locked or unavailable."
    ]
    return lines.joined(separator: "\n")
}

/// `lumen catalog export <path>` writes the engine catalog. `lumen catalog check <path>` exits 1 when the file differs.
func runCatalog(_ arguments: [String]) -> Int32 {
    guard arguments.count == 2, ["export", "check"].contains(arguments[0]) else {
        FileHandle.standardError.write(Data("Usage: lumen catalog export|check <path>\n".utf8))
        return 2
    }
    let url = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath)
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(EngineCatalog.build()) + Data("\n".utf8)
        if arguments[0] == "export" {
            try data.write(to: url, options: .atomic)
            return 0
        }
        guard (try? Data(contentsOf: url)) == data else {
            FileHandle.standardError.write(Data("\(url.path) differs from the engine catalog. Run lumen catalog export.\n".utf8))
            return 1
        }
        return 0
    } catch {
        FileHandle.standardError.write(Data("catalog: \(error)\n".utf8))
        return 1
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty || ["help", "--help", "-h"].contains(arguments[0]) {
    print(helpText())
    exit(0)
}
if arguments.first == "catalog" {
    exit(runCatalog(Array(arguments.dropFirst())))
}
exit(await CLI.run(arguments))
