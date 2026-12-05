import Foundation
import LumenComponents
import Testing
@testable import LumenControl

@Suite("CommandInput")
struct CommandInputTests {
    private func command(_ name: String) throws -> Command {
        try #require(CommandTable.command(named: name))
    }

    private func parse(_ name: String, _ arguments: [String]) throws -> ParsedCommandLine {
        try CommandInput.parse(arguments, for: try command(name))
    }

    private func object(_ line: ParsedCommandLine) throws -> [String: JSONValue] {
        guard case .object(let fields) = line.input else { throw CommandInputTestError.notAnObject }
        return fields
    }

    @Test("string stays a string even when it looks like a number")
    func stringStaysString() throws {
        let fields = try object(try parse("scene.find", ["--text", "007", "--tag=12"]))
        #expect(fields["text"] == .string("007"))
        #expect(fields["tag"] == .string("12"))
    }

    @Test("integer and number parse as numbers")
    func numbers() throws {
        #expect(try object(try parse("scene.find", ["--limit", "5", "--offset", "10"]))["limit"] == .number(5))
        #expect(try object(try parse("scene.render", ["--ref", "a/b", "--time", "1.5", "--maxEdge", "640"]))["time"] == .number(1.5))
    }

    @Test("a boolean flag with no value is true; true and false are read")
    func booleans() throws {
        let edit = ["--ref", "a/b", "--label", "x", "--expectedDigest", "0123456789abcdef"]
        #expect(try object(try parse("library.export", ["--canonical", "--id", "l", "--path", "p"]))["canonical"] == .bool(true))
        #expect(try object(try parse("library.export", ["--id", "l", "--path", "p", "--canonical"]))["canonical"] == .bool(true))
        #expect(try object(try parse("library.export", ["--canonical", "false", "--id", "l", "--path", "p"]))["canonical"] == .bool(false))
        #expect(try object(try parse("scene.edit", edit + ["--dryRun", "true"]))["dryRun"] == .bool(true))
    }

    @Test("an array splits on commas and coerces each item; a JSON array is kept")
    func arrays() throws {
        #expect(try object(try parse("scene.nodes", ["--ref", "a/b", "--ids", "title, sub,x"]))["ids"] == .array([.string("title"), .string("sub"), .string("x")]))
        #expect(try object(try parse("scene.nodes", ["--ref", "a/b", "--ids", "[\"one\",\"two\"]"]))["ids"] == .array([.string("one"), .string("two")]))
    }

    @Test("an object flag parses as JSON")
    func objects() throws {
        let fields = try object(try parse("scene.create", ["--from", "{\"duplicate\":\"a/b\"}"]))
        #expect(fields["from"] == .object(["duplicate": .string("a/b")]))
    }

    @Test("--json wins over a flag with the same key")
    func jsonWins() throws {
        let fields = try object(try parse("scene.get", ["--ref", "a/b", "--json", "{\"ref\":\"c/d\",\"limit\":3}"]))
        #expect(fields["ref"] == .string("c/d"))
        #expect(fields["limit"] == .number(3))
    }

    @Test("--format and --out")
    func formatAndOut() throws {
        let line = try parse("scene.render", ["--ref", "a/b", "--format", "text", "--out", "/tmp/x.png"])
        #expect(line.format == .text)
        #expect(line.out == "/tmp/x.png")
        #expect(try parse("scene.get", ["--ref", "a/b"]).format == .json)
    }

    @Test("bad input is badRequest with a fix")
    func badInput() throws {
        let cases: [(String, [String])] = [
            ("scene.find", ["--limit", "many"]),
            ("scene.find", ["--nothing", "x"]),
            ("scene.find", ["--limit"]),
            ("scene.find", ["stray"]),
            ("scene.find", ["--json", "[1]"]),
            ("scene.find", ["--format", "xml"]),
            ("scene.get", ["--ref", "a/b", "--out", "x.png"]),
            ("scene.render", ["--ref", "a/b", "--time", "soon"]),
            ("scene.create", ["--from", "[1]"])
        ]
        for (name, arguments) in cases {
            do {
                _ = try parse(name, arguments)
                Issue.record("\(name) \(arguments) did not fail")
            } catch let failure as ControlFailure {
                #expect(failure.code == .badRequest, "\(name) \(arguments)")
                #expect(!failure.fix.isEmpty, "\(name) \(arguments)")
            }
        }
    }
}

private enum CommandInputTestError: Error { case notAnObject }
