import Foundation
import LumenComponents

extension ComponentCatalog {
    /// The catalog file that ships with the package (`Resources/components.v1.json`, `Bundle.module`).
    /// - Throws: when the resource is missing or does not decode.
    public static func shipped() throws -> ComponentCatalog {
        let name = "components.v1"
        guard let url = Bundle.module.url(forResource: name, withExtension: "json")
            ?? Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Resources") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The resource components.v1.json is missing from the LumenEdit bundle."])
        }
        return try decode(Data(contentsOf: url))
    }
}
