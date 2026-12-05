import Foundation

public enum SceneStoreError: Error, Equatable, CustomStringConvertible {
    case unsupportedSchema(Int)
    case unreadable(String)
    case invalid(String)
    case writeFailed(String)

    public var description: String {
        switch self {
        case .unsupportedSchema(let version):
            return "Scene schemaVersion \(version) is not supported. This app reads schemaVersion 1."
        case .unreadable(let message):
            return message
        case .invalid(let message):
            return message
        case .writeFailed(let message):
            return message
        }
    }
}

/// Reads and writes scene files (`Schemas/scene.v1.schema.json`).
public enum SceneStore {
    /// - Ensures: `meta`, `filters`, `timeline`, and `export` (with `hide`) survive a later `save` (I-APP-SCN-3).
    /// - Throws: `SceneStoreError.unreadable`, `.invalid`, or `.unsupportedSchema` for `schemaVersion != 1` (I-APP-SCN-1).
    public static func load(from url: URL) throws -> SceneDocument {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw SceneStoreError.unreadable("Cannot read \(url.path): \(error.localizedDescription)")
        }
        do {
            return try decoder().decode(SceneDocument.self, from: data)
        } catch let error as SceneStoreError {
            throw error
        } catch {
            throw SceneStoreError.invalid("Cannot parse \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// - Requires: `url` is not inside a `Libraries/` folder; the app writes library files only through `scenelib`
    ///   or by hand (I-APP-SCN-3, CAVEATS C9).
    /// - Ensures: an atomic write of pretty, key-sorted JSON; the file decodes to an equal document.
    /// - Throws: `SceneStoreError.unsupportedSchema` before any write; `.writeFailed`.
    public static func save(_ document: SceneDocument, to url: URL) throws {
        guard document.schemaVersion == SceneDocument.currentSchemaVersion else {
            throw SceneStoreError.unsupportedSchema(document.schemaVersion)
        }
        let data: Data
        do {
            data = try encoder().encode(document)
        } catch {
            throw SceneStoreError.writeFailed(error.localizedDescription)
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            throw SceneStoreError.writeFailed("Cannot write \(url.path): \(error.localizedDescription)")
        }
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        JSONDecoder()
    }
}
