import Foundation
import LumenControl

/// Writes to the two standard streams. Nothing else in the `lumen` target prints, so `mcp` keeps stdout clean.
enum Output {
    static func stdout(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    static func stderr(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    /// One failure as one JSON object on stderr: `{"error":{"code":...,"message":...,"fix":...}}`.
    static func failure(_ failure: ControlFailure) {
        stderr(CommandTable.render(.failure(failure), format: .json))
    }

    /// Compact JSON with sorted keys.
    static func json(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }

    /// The process exit code of a failure: 2 `.badRequest` or `.invalid`; 3 `.notFound`; 4 `.conflict`; 5 `.locked` or `.unavailable`; 1 else.
    static func exitCode(for code: ControlFailure.Code) -> Int32 {
        switch code {
        case .badRequest, .invalid: 2
        case .notFound: 3
        case .conflict: 4
        case .locked, .unavailable: 5
        case .internalError: 1
        }
    }
}
