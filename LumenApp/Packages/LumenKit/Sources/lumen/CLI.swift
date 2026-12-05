import Foundation
import LumenComponents
import LumenControl

/// The command line front end. It runs `CommandTable` through `ServiceConnector`.
/// It holds no store and no connection between calls; each request connects on its own. `lumen watch` is the one
/// long connection.
enum CLI {
    /// Runs `lumen <command> ...`.
    ///
    /// Contract: `lumen <command> [--json '<input object>'] [--<key> <value> ...] [--format json|text]`.
    /// - `--<key> <value>` flags build the same input object as `--json`. `--json` wins: a key in `--json` replaces the same flag.
    /// - A flag value is coerced by the `type` that the command's `inputSchema` gives that key: `string` stays a string
    ///   even if it looks like a number (`--id 007`); `integer` and `number` parse as numbers; `boolean` takes
    ///   `true`/`false` (a flag with no value is `true`); `array` splits on commas and coerces each item by `items`;
    ///   `object` parses as JSON. A value that does not fit its type is `ControlFailure(.badRequest)` with a `fix`.
    ///   A key that is not in the schema is `.badRequest`. (`CommandInput.parse` does this.)
    /// - Ensures: the response is on stdout in the chosen format (default json); a `ControlFailure` is one JSON
    ///   object on stderr.
    /// - Ensures: exit code 0 ok; 2 `.badRequest` or `.invalid`; 3 `.notFound`; 4 `.conflict`;
    ///   5 `.locked` or `.unavailable`; 1 anything else.
    /// - Each command: `command.decode(input)`, then `ServiceConnector.run(request, environment:)`.
    /// - `page.render --out <path>` does the same for the picture of a page (the digest is the page digest).
    /// - `scene.render --out <path>` writes the PNG to the file and prints `{"digest":...,"height":...,"path":...,"width":...}`.
    /// - `lumen watch` prints one JSON `ControlEvent` per line until interrupted (needs the app's socket). It uses
    ///   `ServiceConnector.watch` and so reconnects after the app restarts.
    /// - `lumen doctor` checks the store, the socket, the app and the catalog and prints one JSON checklist.
    /// - `lumen mcp` runs `MCPServer.run()`.
    /// - Requires: `arguments` excludes the program name and is not empty.
    static func run(_ arguments: [String]) async -> Int32 {
        let environment = ProcessInfo.processInfo.environment
        let name = arguments[0]
        let rest = Array(arguments.dropFirst())
        switch name {
        case "watch": return await watch(environment: environment)
        case "doctor": return await Doctor.run(environment: environment)
        case "mcp": return await mcp()
        default: return await command(named: name, arguments: rest, environment: environment)
        }
    }

    private static func command(named name: String, arguments: [String], environment: [String: String]) async -> Int32 {
        guard let command = CommandTable.command(named: name) else {
            return fail(ControlFailure(code: .badRequest, message: "There is no command \"\(name)\".", fix: "Run `lumen help` to list the commands."))
        }
        do {
            let line = try CommandInput.parse(arguments, for: command)
            let request = try command.decode(line.input)
            let response = await ServiceConnector.run(request, environment: environment)
            return emit(response, line: line)
        } catch {
            return fail(error)
        }
    }

    /// Prints the response; a failure goes to stderr as JSON.
    private static func emit(_ response: ControlResponse, line: ParsedCommandLine) -> Int32 {
        if case .failure(let failure) = response { return fail(failure) }
        if let path = line.out, let image = pngOf(response) {
            return writeImage(image.png, width: image.width, height: image.height, digest: image.digest, to: path)
        }
        Output.stdout(CommandTable.render(response, format: line.format))
        return 0
    }

    /// The PNG of a render response (`.image` of scene.render, `.pageImage` of page.render) with its size and digest.
    private static func pngOf(_ response: ControlResponse) -> (png: Data, width: Int, height: Int, digest: String)? {
        switch response {
        case .image(let png, let width, let height, let digest): return (png, width, height, digest.description)
        case .pageImage(let png, let width, let height, let digest): return (png, width, height, digest.description)
        default: return nil
        }
    }

    /// Writes the PNG of `scene.render --out` or `page.render --out`. A file that cannot be written is a failure with a `fix`.
    private static func writeImage(_ png: Data, width: Int, height: Int, digest: String, to path: String) -> Int32 {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        do {
            try png.write(to: url, options: .atomic)
        } catch {
            return fail(ControlFailure(code: .badRequest, message: "The file \(url.path) cannot be written: \(error.localizedDescription)", fix: "Send --out with a path in a folder that exists and that you can write to."))
        }
        Output.stdout(Output.json(JSONValue.object(["path": .string(url.path), "width": .number(Double(width)), "height": .number(Double(height)), "digest": .string(digest)])))
        return 0
    }

    private static func fail(_ failure: ControlFailure) -> Int32 {
        Output.failure(failure)
        return Output.exitCode(for: failure.code)
    }

    private static func watch(environment: [String: String]) async -> Int32 {
        for await event in ServiceConnector.watch(environment: environment) {
            Output.stdout(Output.json(event))
        }
        return 0
    }

    private static func mcp() async -> Int32 {
        do {
            try await MCPServer.run()
            return 0
        } catch {
            Output.stderr("mcp: \(error.localizedDescription)")
            return 1
        }
    }
}
