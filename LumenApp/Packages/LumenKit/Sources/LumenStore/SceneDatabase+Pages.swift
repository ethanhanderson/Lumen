import Foundation
import LumenComponents
import LumenEdit

// Pages and frames of the scene database. A library is a design file, a category is a PAGE, and a scene is a FRAME on its page
// (`LumenComponents/PageCanvas.swift`, I-APP-PAGE-1). Nothing stores a place: the store computes the frames of a page with
// `PageLayout.automatic(_:aspect:)` at `PageLayout.defaultAspect`. A view that has a shape of its own computes its own layout.

extension SceneRecord {
    var frameSize: FrameSize { FrameSize(sceneID: sceneID, width: width, height: height) }
}

extension SceneDatabase {
    /// Reads one page.
    /// - Requires: `key` is `<library id>/<category id>`.
    /// - Ensures: `frames` are the scenes of the category in scene order (`order`, then `sceneID`), each with the size of its
    ///   scene canvas, the `sceneDigest` of its document, its `kind`, its `name` and its `origin`, and its `link` (the source of a linked copy, I-APP-LINK-1).
    /// - Ensures: the `rect` of each frame comes from `PageLayout.automatic(sizes, aspect: PageLayout.defaultAspect)`, so no frame
    ///   overlaps another (I-APP-PAGE-1) and the first frame is at (0, 0).
    /// - Ensures: `bounds == PageLayout.bounds(of:)` of the frames (nil for an empty page); `digest == PageDigest.of(frames)`;
    ///   `category` is the summary of the category.
    /// - Ensures: it loads no scene document and changes no row.
    /// - Throws: `.closed`; `.unknownLibrary`; `.unknownCategory(<category id>)` when `key` is not a stored category (also
    ///   for a text that is not `<library>/<category>`); `.io`.
    public func page(_ key: String) throws -> PageSnapshot {
        _ = try openState()
        let found = try pageRows(key)
        return pageSnapshot(of: found.category, rows: found.rows)
    }

    /// Reads every page of a library.
    /// - Ensures: one `PageSnapshot` for each category of `library`, by category `order`, then `categoryID`, each equal to
    ///   `page("<library>/<category>")`. An empty category gives a page with no frame.
    /// - Throws: `.closed`; `.unknownLibrary(library)`; `.io`.
    public func pages(in library: String) throws -> [PageSnapshot] {
        _ = try openState()
        _ = try libraryRecord(library)
        let byCategory = Dictionary(grouping: try fetch(SceneRecord.inLibrary(library)), by: \.categoryID)
        return try fetch(CategoryRecord.inLibrary(library)).map { category in
            pageSnapshot(of: category, rows: byCategory[category.categoryID, default: []])
        }
    }

    /// A page key `<library id>/<category id>` as its two parts.
    /// - Throws: `.unknownCategory(key)` for a text that is not two non-empty parts.
    func pageKeyParts(_ key: String) throws -> (library: String, category: String) {
        let parts = key.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { throw StoreError.unknownCategory(key) }
        return (String(parts[0]), String(parts[1]))
    }

    /// The category record of a page and its scene rows in scene order. The rows hold the summary columns only: no document loads.
    func pageRows(_ key: String) throws -> (category: CategoryRecord, rows: [SceneRecord]) {
        let parts = try pageKeyParts(key)
        _ = try libraryRecord(parts.library)
        let category = try categoryRecord(library: parts.library, category: parts.category)
        return (category, try fetch(SceneRecord.inCategory(library: parts.library, category: parts.category)))
    }

    func pageSnapshot(of category: CategoryRecord, rows: [SceneRecord]) -> PageSnapshot {
        let frames = PageLayout.automatic(rows.map(\.frameSize), aspect: PageLayout.defaultAspect)
        let infos = zip(rows, frames).map { row, frame in
            PageFrameInfo(
                ref: row.ref, name: row.name, kind: SceneMeta.Kind(rawValue: row.kind) ?? .still, rect: frame.rect,
                sceneDigest: SceneDigest(value: row.digest), origin: row.origin, link: row.linkSource.flatMap { SceneRef($0) }
            )
        }
        return PageSnapshot(
            category: category.summaryValue(sceneCount: rows.count), frames: infos,
            bounds: PageLayout.bounds(of: frames), digest: PageDigest.of(frames)
        )
    }
}
