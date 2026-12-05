import Foundation
import LumenComponents
import LumenControl
import MCP
import Synchronization

/// The MCP server on stdio, for agents (Claude, Codex and others). It holds no store and no connection between tool
/// calls: each call connects on its own through `ServiceConnector.run`, so the app can start or quit between two calls.
enum MCPServer {
    /// Serves until stdin closes.
    ///
    /// Contract (the official Swift SDK `import MCP`, MCP spec 2025-11-25; tools only, no resources):
    /// - One tool per command of `CommandTable.all` where `cliOnly == false`: name `toolName`, description
    ///   `summary`, `inputSchema`, and annotations `readOnlyHint`, `destructiveHint`, `idempotentHint`
    ///   from the table. The list cannot differ from the table (I-APP-CTL-1).
    /// - A tool call: `command.decode(arguments)`, `ServiceConnector.run(request, environment:)`,
    ///   then a text content item `CommandTable.render(response, format: .json)`.
    ///   For `.image` and `.pageImage` (the digest is the page digest), add an image content item (PNG, base64) as well; its text
    ///   names size and digest, not the bytes.
    /// - A `.failure` is `isError: true`; its text carries `message` and `fix`.
    /// - Ensures: never writes anything but protocol messages to stdout (logs go to stderr).
    static func run() async throws {
        let environment = ProcessInfo.processInfo.environment
        let listing = CommandTable.all.filter { !$0.cliOnly }.map(tool(for:))
        let calls = InFlight()
        let server = Server(name: "lumen", version: "1.0.0", capabilities: .init(tools: .init(listChanged: false)))
        await server.withMethodHandler(ListTools.self) { _ in ListTools.Result(tools: listing) }
        await server.withMethodHandler(CallTool.self) { parameters in
            calls.begin()
            defer { calls.end() }
            return await call(parameters, environment: environment)
        }
        try await server.start(transport: StdioTransport())
        await server.waitUntilCompleted()
        await calls.drain()
        await server.stop()
    }

    static func tool(for command: Command) -> Tool {
        Tool(
            name: command.toolName, description: command.summary, inputSchema: MCPValues.value(command.inputSchema),
            annotations: Tool.Annotations(readOnlyHint: command.readOnly, destructiveHint: command.destructive, idempotentHint: command.idempotent, openWorldHint: false))
    }

    static func call(_ parameters: CallTool.Parameters, environment: [String: String]) async -> CallTool.Result {
        guard let command = CommandTable.all.first(where: { $0.toolName == parameters.name && !$0.cliOnly }) else {
            return result(for: .failure(ControlFailure(code: .badRequest, message: "There is no tool named \(parameters.name).", fix: "Call tools/list to get the names of the tools.")))
        }
        let input = JSONValue.object((parameters.arguments ?? [:]).mapValues(MCPValues.jsonValue))
        do {
            let request = try command.decode(input)
            return result(for: await ServiceConnector.run(request, environment: environment))
        } catch {
            return result(for: .failure(error))
        }
    }

    static func result(for response: ControlResponse) -> CallTool.Result {
        switch response {
        case .failure:
            return CallTool.Result(content: [text(CommandTable.render(response, format: .json))], isError: true)
        case .image(let png, let width, let height, let digest):
            return imageResult(png, width: width, height: height, digest: digest.description)
        case .pageImage(let png, let width, let height, let digest):
            return imageResult(png, width: width, height: height, digest: digest.description)
        default:
            return CallTool.Result(content: [text(CommandTable.render(response, format: .json))])
        }
    }

    /// A text item with size and digest, and the PNG as an image item.
    private static func imageResult(_ png: Data, width: Int, height: Int, digest: String) -> CallTool.Result {
        let summary = Output.json(JSONValue.object(["width": .number(Double(width)), "height": .number(Double(height)), "digest": .string(digest)]))
        return CallTool.Result(content: [text(summary), .image(data: png.base64EncodedString(), mimeType: "image/png", annotations: nil, _meta: nil)])
    }

    private static func text(_ string: String) -> Tool.Content {
        .text(text: string, annotations: nil, _meta: nil)
    }
}

/// Counts the tool calls that run now, so that the process does not end before the last response is written.
final class InFlight: Sendable {
    private let count = Mutex(0)

    func begin() { count.withLock { $0 += 1 } }
    func end() { count.withLock { $0 -= 1 } }

    /// Waits until no call runs, then a short moment for the writer of the last response.
    func drain() async {
        while count.withLock({ $0 }) > 0 { try? await Task.sleep(for: .milliseconds(50)) }
        try? await Task.sleep(for: .milliseconds(200))
    }
}
