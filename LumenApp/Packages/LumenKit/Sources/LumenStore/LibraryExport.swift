import Foundation
import LumenComponents
import LumenEdit
import SwiftData

// Private steps of `exportLibrary` and `drift`. The contracts are in `LibraryExchange.swift`.

/// One file that the store would write for a library, and what it must hold.
struct ExpectedFile {
    enum Content {
        /// A manifest: the exact bytes.
        case bytes(Data)
        /// A scene: the digest of its document.
        case sceneDigest(String)
    }

    var path: String
    var content: Content
}

extension SceneDatabase {
    func encodeManifest<T: Encodable>(_ manifest: T) throws -> Data {
        do {
            return try SceneStore.encoder().encode(manifest)
        } catch {
            throw StoreError.io("Cannot encode a manifest: \(error)")
        }
    }

    /// Writes `bytes` to `path` in `folder` unless the file already holds them. Appends the path when it wrote.
    func writeIfChanged(_ bytes: Data, path: String, folder: URL, written: inout [String]) throws {
        let url = folder.appendingPathComponent(path)
        if let existing = try? Data(contentsOf: url), existing == bytes { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url, options: .atomic)
        } catch {
            throw StoreError.io("Cannot write \(url.path): \(error.localizedDescription)")
        }
        written.append(path)
    }

    /// Writes the library file, each category file, and each scene file; with `updatesSource`, sets the source fields of what it
    /// wrote or kept. A caller that must change no row (a reader, or a `canonical` export) passes `updatesSource: false`. With
    /// `canonical`, a scene is written by the canonical encoder even when its `sourceText` is known.
    func exportRecords(of library: LibraryRecord, to folder: URL, canonical: Bool, updatesSource: Bool, written: inout [String]) throws {
        let categories = try fetch(CategoryRecord.inLibrary(library.id))
        let libraryBytes = try library.sourceText ?? encodeManifest(library.manifest(categoryPaths: categories.map(\.sourcePath)))
        try writeIfChanged(libraryBytes, path: library.sourcePath, folder: folder, written: &written)
        if updatesSource, library.sourceText == nil {
            library.sourceText = libraryBytes
            library.sourceDigest = sha256Hex(libraryBytes)
        }
        for category in categories {
            let scenes = try fetch(SceneRecord.inCategory(library: library.id, category: category.categoryID))
            let paths = scenes.map { relativePath($0.sourcePath, toFolderOf: category.sourcePath) }
            let bytes = try category.sourceText ?? encodeManifest(category.manifest(scenePaths: paths, links: linkMap(of: scenes)))
            try writeIfChanged(bytes, path: category.sourcePath, folder: folder, written: &written)
            if updatesSource, category.sourceText == nil {
                category.sourceText = bytes
                category.sourceDigest = sha256Hex(bytes)
            }
            for scene in scenes {
                try exportScene(scene, to: folder, canonical: canonical, updatesSource: updatesSource, written: &written)
            }
        }
    }

    private func exportScene(_ scene: SceneRecord, to folder: URL, canonical: Bool, updatesSource: Bool, written: inout [String]) throws {
        let blob = try blob(of: scene)
        let bytes = canonical ? blob.document : (blob.sourceText ?? blob.document)
        try writeIfChanged(bytes, path: scene.sourcePath, folder: folder, written: &written)
        if updatesSource, blob.sourceText == nil {
            try keepSource(SourceBytes(bytes), in: scene)
        }
    }

    /// The linked copies among `scenes`: scene id to source ref (I-APP-LINK-1).
    func linkMap(of scenes: [SceneRecord]) -> [String: String] {
        var links: [String: String] = [:]
        for scene in scenes { if let source = scene.linkSource { links[scene.sceneID] = source } }
        return links
    }

    // MARK: Drift

    func expectedFiles(of library: LibraryRecord) throws -> [ExpectedFile] {
        let categories = try fetch(CategoryRecord.inLibrary(library.id))
        let libraryBytes = try library.sourceText ?? encodeManifest(library.manifest(categoryPaths: categories.map(\.sourcePath)))
        var files = [ExpectedFile(path: library.sourcePath, content: .bytes(libraryBytes))]
        for category in categories {
            let scenes = try fetch(SceneRecord.inCategory(library: library.id, category: category.categoryID))
            let paths = scenes.map { relativePath($0.sourcePath, toFolderOf: category.sourcePath) }
            let bytes = try category.sourceText ?? encodeManifest(category.manifest(scenePaths: paths, links: linkMap(of: scenes)))
            files.append(ExpectedFile(path: category.sourcePath, content: .bytes(bytes)))
            files += scenes.map { ExpectedFile(path: $0.sourcePath, content: .sceneDigest($0.digest)) }
        }
        return files
    }

    /// How the file of `expectation` differs from the store; nil when it matches.
    func driftKind(of expectation: ExpectedFile, in folder: URL) -> LibraryDrift.Kind? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(expectation.path)) else { return .onlyInStore }
        switch expectation.content {
        case .bytes(let expected):
            return data == expected ? nil : .different
        case .sceneDigest(let expected):
            guard let document = try? SceneCanonical.decode(data) else { return .different }
            return SceneDigest.of(document).value == expected ? nil : .different
        }
    }

    /// The library, category, and scene files under `folder`, as paths relative to it.
    func libraryFilePaths(in folder: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: folder.path) else { return [] }
        return walker.compactMap { $0 as? String }.filter { path in
            path == LibraryManifest.fileName || path.hasSuffix("/" + CategoryManifest.fileName) || path.hasSuffix(".lumen.json")
        }
    }
}
