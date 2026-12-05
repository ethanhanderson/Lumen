import Foundation
import Testing
@testable import SceneLibraryKit

let folders = AppFolders.located()

/// Every JSON file in the libraries that `scenelib` writes reads and writes back to the same bytes, so a job that changes
/// one value does not reformat the rest of a file. A file that `lumen library.export` wrote after a store edit uses the
/// store's canonical encoder (`"key" : value`, I-APP-DB-3); `ShippedLibrariesTests` in LumenKit round-trips those.
@Test func libraryFilesRoundTrip() throws {
    let walker = try #require(FileManager.default.enumerator(at: folders.libraries, includingPropertiesForKeys: nil))
    var count = 0
    for case let url as URL in walker where url.pathExtension == "json" {
        let data = try Data(contentsOf: url)
        if String(decoding: data.prefix(4096), as: UTF8.self).contains("\" : ") { continue }
        let text = JSONText.file(try JSONText.parse(data))
        #expect(text == String(decoding: data, as: UTF8.self), "\(url.path)")
        count += 1
    }
    #expect(count > 20)
}

@Test func writesPythonFloats() {
    #expect(JSONText.encode([1.0, 0.1, 0.00001, 24.0, -0.188, 1e16, 0.208333333]) ==
            "[\n  1.0,\n  0.1,\n  1e-05,\n  24.0,\n  -0.188,\n  1e+16,\n  0.208333333\n]")
    #expect(JSONText.encode(["a": [], "b": [:], "c": "x\"\\\n\u{01}é"]) ==
            "{\n  \"a\": [],\n  \"b\": {},\n  \"c\": \"x\\\"\\\\\\n\\u0001é\"\n}")
}

@Test func roundsLikePython() {
    #expect(pythonRound(5.0 / 24.0, 9) == 0.208333333)
    #expect(pythonRound(633.0 / 1920.0, 6) == 0.329688)
    #expect(pythonRound(2.675, 2) == 2.67)       // 2.675 is 2.67499999… in binary
    #expect(pythonRound(0.5) == 0)
    #expect(pythonRound(1.5) == 2)
}

@Test func objectKeysKeepTheirPlace() {
    var object: JSONObject = ["a": 1, "b": 2]
    object["a"] = 3
    object["c"] = 4
    object["b"] = nil
    #expect(object.keys == ["a", "c"])
    #expect(object.merging(["a": 5, "d": 6]).keys == ["a", "c", "d"])
}

@Test(arguments: ["examples", "lower-thirds"])
func generatedScenesAreUpToDate(job: String) throws {
    let plan = job == "examples" ? try ExamplesLibrary.plan(folders) : try LowerThirds.plan(folders)
    #expect(plan.pending().map(\.path) == [])
}

// MARK: Library layout

/// `Libraries/<folder>/<library id>/library.json`: a library is found by its id, and a missing one gets the default path.
@Test func libraryFolderFollowsTheLayout() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "scenelib-layout-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let library = root.appending(path: "Libraries/group/ncbf-live")
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: library.appending(path: "library.json"))
    let tree = AppFolders(app: root, engine: root)
    #expect(tree.libraryFolder(id: "ncbf-live").standardizedFileURL == library.standardizedFileURL)
    #expect(tree.libraryFolders().map(\.lastPathComponent) == ["ncbf-live"])
    #expect(tree.libraryFolder(id: "examples").path.hasSuffix("Libraries/examples/examples"))
    #expect(tree.scene(library: "ncbf-live", category: "overlays", id: "a").path
            .hasSuffix("Libraries/group/ncbf-live/categories/overlays/scenes/a.lumen.json"))
    #expect(AppFolders.libraryID(ofScene: tree.scene(library: "ncbf-live", category: "overlays", id: "a")) == "ncbf-live")
}
