import Foundation
import LumenComponents
import Testing

@testable import LumenStore

/// `StoreChange.Kind.moved` for an order-only update, read through a second container.
@Suite struct StoreChangeKindTests {
    private func open() async throws -> (writer: SceneDatabase, reader: SceneDatabase, location: StoreLocation) {
        let location = StoreLocation(directory: reviseFolder("kinds"))
        let writer = try SceneDatabase.open(location, role: .writer, catalog: reviseCatalog)
        let folder = try writeReviseLibrary(categories: [FolderCategory("a", scenes: ["a1", "a2", "a3"])])
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await writer.importLibrary(from: folder, author: .importer, generatedScenes: [:])
        let reader = try SceneDatabase.open(location, role: .reader, catalog: reviseCatalog)
        return (writer, reader, location)
    }

    @Test("an order-only update is reported as moved")
    func reorderIsMoved() async throws {
        let (writer, reader, location) = try await open()
        defer { try? FileManager.default.removeItem(at: location.directory) }
        let start = try await reader.changes(after: nil)
        try await writer.move(SceneRef(library: "lib", scene: "a3"), toCategory: "a", index: 0)
        let seen = try await reader.changes(after: start.token)
        #expect(!seen.changes.isEmpty)
        #expect(seen.changes.allSatisfy { $0.kind == .moved })
        #expect(seen.changes.contains { $0.ref.scene == "a3" })
    }
}
