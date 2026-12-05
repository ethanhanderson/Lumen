import CryptoKit
import Foundation
import LumenComponents

/// The one byte form of a scene that the store keeps and the digest hashes.
public enum SceneCanonical {
    /// Encodes `document` with `SceneStore.encoder()` (sorted keys), the form that `SceneStore.save` writes.
    /// - Ensures: `decode(data(d)) == d` for every document that `SceneValidator` accepts.
    public static func data(_ document: SceneDocument) throws -> Data {
        try SceneStore.encoder().encode(document)
    }

    /// Decodes the canonical form.
    public static func decode(_ data: Data) throws -> SceneDocument {
        try SceneStore.decoder().decode(SceneDocument.self, from: data)
    }
}

/// The identity of one scene state. A reader gets it with the scene; a writer sends it back (I-APP-EDIT-1).
/// Wire form: ONE JSON string, the 16 hex characters (`"3fa9c01d7be24a60"`), not an object.
public struct SceneDigest: Hashable, Codable, Sendable, CustomStringConvertible {
    /// 16 lowercase hex characters: the first 8 bytes of the SHA-256 of `SceneCanonical.data`.
    public let value: String

    public init(value: String) {
        self.value = value
    }

    /// Reads the one-string wire form.
    /// - Throws: `DecodingError.dataCorrupted` unless the string is 16 lowercase hex characters.
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard text.utf8.count == 16, text.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "A digest is 16 lowercase hex characters."))
        }
        self.value = text
    }

    /// Writes the one-string wire form.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    /// The digest of `document`.
    /// - Ensures: two documents with the same canonical bytes (`SceneCanonical.data`) have the same digest; a
    ///   changed prop, node, track, or canvas value gives another digest.
    /// - Ensures: a document that cannot encode (a non-finite number) has the fixed digest `0000000000000000`.
    ///   `SceneValidator` reports such a document (`nonFiniteNumber`), so the store never keeps one.
    public static func of(_ document: SceneDocument) -> SceneDigest {
        guard let bytes = try? SceneCanonical.data(document) else { return SceneDigest(value: "0000000000000000") }
        let hash = SHA256.hash(data: bytes)
        let hex = hash.prefix(8).map { byte -> String in
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }
        return SceneDigest(value: hex.joined())
    }

    public var description: String { value }
}
