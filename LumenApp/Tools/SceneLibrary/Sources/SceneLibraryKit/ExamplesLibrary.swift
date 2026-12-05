import Foundation

/// The Examples library (`Libraries/examples/examples`), built from the hand-made scene files in `Lumen/Scenes/Examples/`.
///
/// Each example file is copied to `categories/<category>/scenes/<id>.lumen.json` with a `meta` block from the table
/// below. Its `id` becomes the file name, so ids are unique and name the asset folders. Change a name, a category or
/// the order here, then run `scenelib examples`.
public enum ExamplesLibrary {
    static let manifest: JSONObject = [
        "schemaVersion": 1,
        "id": "examples",
        "name": "Examples",
        "summary": "Engine feature demos: grain, ink, bloom, warps and other effects.",
        "symbol": "sparkles",
        "assets": "assets",
        "order": 10,
    ]

    struct Category {
        var manifest: JSONObject
        var scenes: [(stem: String, meta: JSONObject)]
    }

    static func meta(_ name: String, _ summary: String, _ tags: [String]) -> JSONObject {
        ["name": .string(name), "summary": .string(summary), "kind": "still", "tags": .array(tags.map(JSON.string))]
    }

    static let categories: [Category] = [
        Category(manifest: ["schemaVersion": 1, "id": "grain", "name": "Grain", "summary": "FilmGrain looks on line art",
                            "symbol": "circle.dotted", "media": "image"], scenes: [
            ("grain-stipple", meta("Stipple Grain", "Hard stipple grain with bloom.", ["grain", "bloom"])),
            ("grain-fibers", meta("Fibre Grain", "Fibre grain with bloom.", ["grain", "bloom"])),
            ("grain-spray", meta("Spray Grain", "Spray grain with scatter and bloom.", ["grain", "bloom"])),
        ]),
        Category(manifest: ["schemaVersion": 1, "id": "ink-and-bloom", "name": "Ink and Bloom", "summary": "Printed type and glow",
                            "symbol": "textformat", "media": "image"], scenes: [
            ("ink-print", meta("Ink Print", "TextTexture ink offset and toner grain.", ["ink", "type"])),
            ("best-is-yet", meta("The Best Is Yet to Come", "Poster type with ink texture, bloom and grain.", ["ink", "type", "bloom", "poster"])),
            ("go-beyond-numbers", meta("Go Beyond Numbers", "Poster type with ink texture.", ["ink", "type", "poster"])),
            ("nature-is-beatiful", meta("Nature Is Beautiful", "Poster type with ink texture.", ["ink", "type", "poster"])),
        ]),
        Category(manifest: ["schemaVersion": 1, "id": "effects", "name": "Effects", "summary": "Warps, halation, gradient maps and glass",
                            "symbol": "wand.and.stars", "media": "image"], scenes: [
            ("shine-halation", meta("Shine Halation", "Halation glow and streak on warped type.", ["halation", "warp", "poster"])),
            ("illusion-envelope", meta("Envelope Warp", "Warp envelope with halation.", ["warp", "halation"])),
            ("flow-liquid", meta("Liquid Warp", "Liquify warp on ink type.", ["warp", "ink"])),
            ("gradient-maps", meta("Gradient Map", "Gradient-map workflow: blur, ink noise, smudge, map.", ["gradient map", "poster"])),
        ]),
        Category(manifest: ["schemaVersion": 1, "id": "photo", "name": "Photo and Glass", "summary": "Photo scenes with bloom, film stock and glass",
                            "symbol": "photo", "media": "image"], scenes: [
            ("ink-bloom", meta("Ink Bloom", "Ink type over a photo with a bloom.", ["ink", "bloom", "photo"])),
            ("bloom-haze", meta("Bloom Haze", "Photo with bloom mist and film stock.", ["bloom", "photo"])),
        ]),
    ]

    public static func plan(_ folders: AppFolders) throws -> FilePlan {
        let source = folders.app.appending(path: "Lumen/Scenes/Examples")
        let library = folders.libraryFolder(id: "examples")
        var plan = FilePlan()
        var root = manifest
        root["categories"] = .array(categories.map { .string("categories/\($0.manifest["id"]!.string!)/category.json") })
        plan.write(library.appending(path: "library.json"), json: .object(root))

        var stems = Set<String>()
        var written = Set<URL>()
        for category in categories {
            let folder = library.appending(path: "categories/\(category.manifest["id"]!.string!)")
            var categoryManifest = category.manifest
            categoryManifest["scenes"] = .array(category.scenes.map { .string("scenes/\($0.stem)\(SceneFile.suffix)") })
            plan.write(folder.appending(path: "category.json"), json: .object(categoryManifest))
            for (stem, meta) in category.scenes {
                guard stems.insert(stem).inserted else { throw ToolError("\(stem) is listed twice") }
                let url = folder.appending(path: "scenes/\(stem)\(SceneFile.suffix)")
                plan.write(url, json: .object(try scene(source.appending(path: "\(stem)\(SceneFile.suffix)"), stem: stem, meta: meta)))
                written.insert(url.standardizedFileURL)
            }
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: source.path).filter { $0.hasSuffix(SceneFile.suffix) }
        let unlisted = files.map { String($0.dropLast(SceneFile.suffix.count)) }.filter { !stems.contains($0) }.sorted()
        if !unlisted.isEmpty {
            throw ToolError("add these example files to ExamplesLibrary.categories: " + unlisted.joined(separator: ", "))
        }
        for url in sceneFiles(in: library) where !written.contains(url.standardizedFileURL) {
            plan.remove(url)
        }
        return plan
    }

    static func scene(_ url: URL, stem: String, meta: JSONObject) throws -> JSONObject {
        var document = try SceneFile.read(url)
        document["id"] = .string(stem)
        var meta = meta
        // Every example is a static scene: one frame, no timeline (the engine reads `meta.kind`).
        meta["kind"] = "still"
        document["meta"] = .object(meta)
        var canvas = document["canvas"]?.object ?? [:]
        canvas["durationSeconds"] = 0
        canvas["fps"] = 1
        document["canvas"] = .object(canvas)
        document["timeline"] = nil
        return SceneFile.ordered(document)
    }
}
