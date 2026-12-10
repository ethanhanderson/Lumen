import Foundation
import LumenComponents
import LumenEdit
import SwiftData

/// One scene as stored, without decoding: the summary, the canonical document bytes, and the asset folder.
public struct EncodedScene: Sendable, Equatable {
    public var summary: SceneSummary
    /// `SceneCanonical` bytes of the document: what `SceneCanonical.decode` reads and what the engine accepts as scene JSON.
    public var document: Data
    public var assetDirectory: URL?
}

/// The asset folder name of a stored document: `assets.folder`, else the scene id (I-APP-LIB-1).
/// Decodes the bytes only when they hold the text `"folder"`; most scenes do not.
func assetFolderName(in document: Data, sceneID: String) -> String {
    struct Header: Decodable { var assets: SceneAssets? }
    guard document.range(of: Data("\"folder\"".utf8)) != nil,
          let header = try? JSONDecoder().decode(Header.self, from: document) else { return sceneID }
    return header.assets?.folder ?? sceneID
}

extension SceneDatabase {
    /// Every scene of every library with its document bytes, for a reader that needs them all at once (the app launch).
    /// - Ensures: the same scenes and order as `scenes(matching:)` with no filter (library order, category order, scene order).
    /// - Ensures: `summary.nodeCount` is the stored column (see `SceneSummary.nodeCount`), as in `scenes(matching:)`.
    /// - Ensures: `SceneCanonical.decode(document)` equals `scene(summary.ref).document`, and `assetDirectory` equals `scene(summary.ref).assetDirectory`.
    /// - Ensures: uses a constant number of fetches (not one per scene) and builds no document (it reads the text of a stored document only to find `assets.folder`).
    /// - Throws: `StoreError.io`, `.closed`.
    public func encodedScenes() throws -> [EncodedScene] {
        let state = try openState()
        var documents: [String: Data] = [:]
        for blob in try fetch(SceneBlobRecord.documents()) { documents[blob.key] = blob.document }
        var result: [EncodedScene] = []
        var assets = AssetFolders()
        let libraries = try fetch(LibraryRecord.all())
        var folders: [String: URL] = [:]
        var recordsByLibrary: [String: [SceneRecord]] = [:]
        var byKey: [String: SceneRecord] = [:]
        for library in libraries {
            folders[library.id] = try libraryFolder(of: library, location: state.location)
            let records = try fetch(SceneRecord.inLibrary(library.id))
            recordsByLibrary[library.id] = records
            for record in records { byKey[record.key] = record }
        }
        for library in libraries {
            let byCategory = Dictionary(grouping: recordsByLibrary[library.id, default: []], by: \.categoryID)
            for category in try fetch(CategoryRecord.inLibrary(library.id)) {
                for record in byCategory[category.categoryID, default: []] {
                    guard let document = documents[record.key] else {
                        throw StoreError.io("The document of \(record.key) is missing from the store.")
                    }
                    // A linked copy uses the asset folder of its source, as `storedScene` does (I-APP-LINK-1).
                    let owner = record.linkSource.flatMap { byKey[$0] } ?? record
                    let directory = folders[owner.libraryID].flatMap {
                        assets.directory(forSceneFile: $0.appendingPathComponent(owner.sourcePath), folderName: assetFolderName(in: document, sceneID: owner.sceneID))
                    }
                    result.append(EncodedScene(summary: record.summaryValue, document: document, assetDirectory: directory))
                }
            }
        }
        return result
    }

    /// Decodes the documents on all cores.
    /// - Ensures: one `StoredScene` for each input, in the order of the input.
    /// - Throws: `StoreError.io` for the first document that does not decode.
    public nonisolated static func decodeAll(_ scenes: [EncodedScene]) async throws -> [StoredScene] {
        guard !scenes.isEmpty else { return [] }
        let workers = max(1, ProcessInfo.processInfo.activeProcessorCount) 
        let size = (scenes.count + workers - 1) / workers
        let chunks = stride(from: 0, to: scenes.count, by: size).map { Array(scenes[$0..<min($0 + size, scenes.count)]) }
        return try await withThrowingTaskGroup(of: (Int, [StoredScene]).self) { group in
            for (index, chunk) in chunks.enumerated() {
                group.addTask { (index, try chunk.map(decodeOne)) }
            }
            var done: [Int: [StoredScene]] = [:]
            for try await (index, part) in group { done[index] = part }
            return chunks.indices.flatMap { done[$0, default: []] }
        }
    }

    private nonisolated static func decodeOne(_ scene: EncodedScene) throws -> StoredScene {
        do {
            return StoredScene(summary: scene.summary, document: try SceneCanonical.decode(scene.document), assetDirectory: scene.assetDirectory)
        } catch {
            throw StoreError.io("Cannot decode the stored scene \(scene.summary.ref): \(error)")
        }
    }
}

/// `LibraryLoader.assetDirectory(forSceneFile:folderName:)` for many scene files: the same answer, but the folder checks and the read
/// of `library.json` happen once for each scene folder, not once for each scene (the library loader costs 0.1 ms a scene).
/// `assetDirectory` of the batch must equal the one of `scene(_:)`; `ShippedBatchReadTests` proves it on the shipped libraries.
private struct AssetFolders {
    private enum Base {
        /// The scene folder holds `Fonts`, `Shapes` or `Photos` itself.
        case own(URL)
        /// The folder that holds one asset folder for each scene id.
        case assets(URL)
        case none
    }

    private var bases: [String: Base] = [:]

    mutating func directory(forSceneFile file: URL, folderName: String) -> URL? {
        let folder = file.deletingLastPathComponent()
        let base = bases[folder.path] ?? { let found = Self.base(of: folder); bases[folder.path] = found; return found }()
        switch base {
        case .own(let url): return url
        case .none: return nil
        case .assets(let url):
            let candidate = url.appendingPathComponent(folderName, isDirectory: true)
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
    }

    private static func base(of start: URL) -> Base {
        if LibraryLoader.ownAssetFolders.contains(where: { FileManager.default.fileExists(atPath: start.appendingPathComponent($0).path) }) {
            return .own(start)
        }
        var folder = start
        while folder.path != "/" && !folder.path.isEmpty {
            let manifestURL = folder.appendingPathComponent(LibraryManifest.fileName)
            if let data = try? Data(contentsOf: manifestURL), let manifest = try? JSONDecoder().decode(LibraryManifest.self, from: data) {
                return manifest.assets.map { .assets(folder.appendingPathComponent($0, isDirectory: true)) } ?? .none
            }
            folder = folder.deletingLastPathComponent()
        }
        return .none
    }
}
