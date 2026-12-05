import Foundation
import LumenComponents
import LumenEdit
import LumenStore

/// The `.json` form of a response: one compact JSON document with sorted keys. A payload is not wrapped in a case
/// name; a response that has more than one value is an object of them.
enum ResponseJSON {
    static func string(of response: ControlResponse) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value(of: response)), let text = String(data: data, encoding: .utf8) else {
            return "{\"error\":{\"code\":\"internalError\",\"message\":\"The response cannot be written as JSON.\",\"fix\":\"Run the command again.\"}}"
        }
        return text
    }

    static func value(of response: ControlResponse) -> JSONValue {
        switch response {
        case .status(let report): return encode(report)
        case .scenes(let scenes, let total): return .object(["scenes": encode(scenes), "total": .number(Double(total))])
        case .outline(let outline): return encode(outline)
        case .nodes(let nodes, let digest, let missing): return .object(["nodes": encode(nodes), "digest": encode(digest), "missing": encode(missing)])
        case .components(let catalog): return encode(catalog)
        case .edit(let report): return encode(report)
        case .created(let summary): return encode(summary)
        default: return rest(of: response)
        }
    }

    private static func rest(of response: ControlResponse) -> JSONValue {
        switch response {
        case .opened(let ref): return .object(["opened": encode(ref)])
        case .image(let png, let width, let height, let digest):
            return .object(["png_base64": .string(png.base64EncodedString()), "width": .number(Double(width)), "height": .number(Double(height)), "digest": encode(digest)])
        case .history(let revisions): return .object(["revisions": encode(revisions)])
        case .organized: return .object(["organized": .bool(true)])
        case .library(let result): return library(result)
        case .subscribed: return .object(["subscribed": .bool(true)])
        case .failure(let failure): return .object(["error": encode(failure)])
        case .page, .pages, .shown, .pageImage: return pageValue(of: response)
        default: return .null
        }
    }

    /// The JSON of `.page` (the snapshot), `.pages` (`{"pages":[...]}`), `.shown` (`{"shown":<view>}`) and `.pageImage`
    /// (`png_base64`, `width`, `height`, and `digest` as the page digest value, as `.image` does for a scene).
    private static func pageValue(of response: ControlResponse) -> JSONValue {
        switch response {
        case .page(let page): return encode(page)
        case .pages(let pages): return .object(["pages": encode(pages)])
        case .shown(let view): return .object(["shown": encode(view)])
        case .pageImage(let png, let width, let height, let digest):
            return .object(["png_base64": .string(png.base64EncodedString()), "width": .number(Double(width)), "height": .number(Double(height)), "digest": encode(digest)])
        default: return .null
        }
    }

    private static func library(_ result: LibraryResult) -> JSONValue {
        switch result {
        case .imported(let report): return encode(report)
        case .exported(let paths): return .object(["exported": encode(paths)])
        case .drift(let drift): return .object(["drift": encode(drift)])
        case .status(let libraries, let folders): return .object(["libraries": encode(libraries), "folders": encode(folders)])
        case .importedFolder(let report): return encode(report)
        case .folder(let folder): return encode(folder)
        case .folderDeleted(let id): return .object(["deletedFolder": .string(id)])
        case .created(let library): return encode(library)
        case .organized(let result): return encode(result)
        }
    }

    /// The JSON value of any `Encodable`. Dates are ISO 8601 text.
    static func encode<T: Encodable>(_ value: T) -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value), let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .null }
        return json
    }
}

/// The `.text` form of a response: a short table or a few lines for a person.
enum ResponseTextForm {
    static func string(of response: ControlResponse) -> String {
        switch response {
        case .status(let report): return statusText(report)
        case .scenes(let scenes, let total): return sceneTable(scenes, total: total)
        case .outline(let outline): return outlineText(outline)
        case .nodes(let nodes, let digest, let missing): return nodesText(nodes, digest: digest, missing: missing)
        case .components(let catalog): return componentsText(catalog)
        case .edit(let report): return editText(report)
        case .created(let summary): return "created \(summary.ref) (revision \(summary.revision), digest \(summary.digest))"
        default: return rest(of: response)
        }
    }

    private static func rest(of response: ControlResponse) -> String {
        switch response {
        case .opened(let ref): return "opened \(ref)"
        case .image(let png, let width, let height, let digest):
            return "image \(width)x\(height), digest \(digest), \(png.count) bytes of PNG (not shown as text; use --format json or --out)"
        case .history(let revisions): return historyText(revisions)
        case .organized: return "done"
        case .library(let result): return libraryText(result)
        case .subscribed: return "subscribed"
        case .failure(let failure): return failureText(failure)
        case .page, .pages, .shown, .pageImage: return pageText(of: response)
        default: return ""
        }
    }

    /// The text of `.page` (a header with the digest and one line for each frame: ref, rectangle, size), `.pages` (a table) `.shown`, and `.pageImage`
    /// (`page image WxH, digest <page digest>, N bytes of PNG (not shown as text; use --format json or --out)`).
    private static func pageText(of response: ControlResponse) -> String {
        switch response {
        case .page(let page): return pageDetail(page)
        case .pages(let pages): return pageList(pages)
        case .shown(let view): return shownText(view)
        case .pageImage(let png, let width, let height, let digest):
            return "page image \(width)x\(height), digest \(digest), \(png.count) bytes of PNG (not shown as text; use --format json or --out)"
        default: return ""
        }
    }

    private static func pageDetail(_ page: PageSnapshot) -> String {
        var header = "page \(page.category.id) \"\(page.category.name)\", digest \(page.digest), \(page.frames.count) frame(s)"
        if let bounds = page.bounds { header += ", bounds \(rectText(bounds))" }
        guard !page.frames.isEmpty else { return header }
        let rows = page.frames.map { frame in
            [frame.ref.description, frame.name, number(frame.rect.x), number(frame.rect.y), number(frame.rect.width), number(frame.rect.height)]
        }
        return header + "\n" + table(["FRAME", "NAME", "X", "Y", "WIDTH", "HEIGHT"], rows)
    }

    private static func pageList(_ pages: [PageSummary]) -> String {
        guard !pages.isEmpty else { return "no pages" }
        let rows = pages.map { [$0.key, $0.name, $0.media.rawValue, "\($0.frameCount)", $0.digest.description] }
        return table(["PAGE", "NAME", "MEDIA", "FRAMES", "DIGEST"], rows) + "\n\(pages.count) page(s)"
    }

    private static func shownText(_ view: CanvasView) -> String {
        switch view {
        case .page(let key): return "showing page \(key)"
        case .focused(let page, let sceneID): return "showing frame \(sceneID) of page \(page)"
        }
    }

    private static func rectText(_ rect: FrameRect) -> String {
        "\(number(rect.x)),\(number(rect.y)) \(number(rect.width))x\(number(rect.height))"
    }

    /// A whole number without a fraction; any other number with one decimal.
    private static func number(_ value: Double) -> String {
        value.rounded() == value && abs(value) < 1e15 ? String(Int(value)) : String(format: "%.1f", value)
    }

    private static func statusText(_ report: StatusReport) -> String {
        [
            "app: \(report.appRunning ? "running" : "not running")",
            "open scene: \(report.openScene?.description ?? "none")",
            "store: \(report.storePath)",
            "scenes: \(report.sceneCount)",
            "catalog version: \(report.catalogVersion)",
            "protocol version: \(report.protocolVersion)"
        ].joined(separator: "\n")
    }

    private static func sceneTable(_ scenes: [SceneSummary], total: Int) -> String {
        let rows = scenes.map { [$0.ref.description, $0.kind.rawValue, "\($0.width)x\($0.height)", "r\($0.revision)", $0.digest.description, $0.name] }
        let table = table(["REF", "KIND", "SIZE", "REV", "DIGEST", "NAME"], rows)
        return table + "\n\(scenes.count) of \(total) scenes"
    }

    private static func outlineText(_ outline: SceneOutline) -> String {
        var lines = ["\(outline.name) (\(outline.sceneID), \(outline.kind.rawValue), \(outline.canvas.width)x\(outline.canvas.height)) digest \(outline.digest), \(outline.nodeCount) nodes"]
        for node in outline.nodes {
            var line = String(repeating: "  ", count: node.depth) + "\(node.id) \(node.type)"
            if let summary = node.summary { line += " \"\(summary)\"" }
            if !node.animated.isEmpty { line += " animated: \(node.animated.joined(separator: ","))" }
            lines.append(line)
        }
        if outline.truncated { lines.append("(more nodes; raise --limit or use --under)") }
        return lines.joined(separator: "\n")
    }

    private static func nodesText(_ nodes: [NodeDetail], digest: SceneDigest, missing: [String]) -> String {
        var lines = ["digest \(digest)"]
        for detail in nodes {
            lines.append("\(detail.node.id) \(detail.node.type)")
            for prop in detail.props where prop.isSet || prop.isAnimated {
                let value = prop.value.map(json) ?? "-"
                lines.append("  \(prop.spec.name) = \(value)\(prop.isAnimated ? " (animated)" : "")")
            }
            if !detail.children.isEmpty { lines.append("  children: \(detail.children.joined(separator: ", "))") }
            if !detail.filters.isEmpty { lines.append("  filters: \(detail.filters.joined(separator: ", "))") }
        }
        if !missing.isEmpty { lines.append("missing: \(missing.joined(separator: ", "))") }
        return lines.joined(separator: "\n")
    }

    private static func json(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "?"
    }

    private static func componentsText(_ catalog: ComponentCatalog) -> String {
        var lines = ["common: " + catalog.common.map(\.name).joined(separator: ", ")]
        for component in catalog.components {
            lines.append("\(component.name): " + component.props.map(\.name).joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    private static func editText(_ report: EditReport) -> String {
        var lines = [
            "\(report.dryRun ? "dry run of" : "applied") \(report.applied) operation(s) on \(report.ref): digest \(report.digest), revision \(report.revision)",
            "persisted: \(yesNo(report.persisted))  live: \(yesNo(report.live))  undoable: \(yesNo(report.undoable))",
            "changed nodes: \(report.changedNodes.isEmpty ? "none" : report.changedNodes.joined(separator: ", "))"
        ]
        lines += report.warnings.map { "warning: \($0)" }
        return lines.joined(separator: "\n")
    }

    private static func yesNo(_ flag: Bool) -> String { flag ? "yes" : "no" }

    private static func historyText(_ revisions: [RevisionSummary]) -> String {
        let rows = revisions.map { ["r\($0.revision)", $0.digest.description, $0.author.rawValue, "\($0.opCount)", ISO8601DateFormatter().string(from: $0.date), $0.label] }
        return table(["REV", "DIGEST", "AUTHOR", "OPS", "DATE", "LABEL"], rows)
    }

    private static func libraryText(_ result: LibraryResult) -> String {
        switch result {
        case .imported(let report):
            return importText(report)
        case .importedFolder(let report):
            var lines = ["folder \(report.folder): \(report.libraries.count) librarie(s)"]
            lines += report.conflicts.map { "conflict: \($0)" }
            lines += report.libraries.map(importText)
            return lines.joined(separator: "\n")
        case .exported(let paths):
            return paths.isEmpty ? "no files written" : paths.joined(separator: "\n")
        case .drift(let drift):
            return drift.isEmpty ? "no drift" : drift.map { "\($0.kind.rawValue)\t\($0.path)" }.joined(separator: "\n")
        case .status(let libraries, let folders):
            return statusText(libraries, folders: folders)
        case .folder(let folder):
            return "folder \(folder.id) \"\(folder.name)\", \(folder.libraryCount) librarie(s)"
        case .folderDeleted(let id):
            return "deleted folder \(id)"
        case .created(let library):
            return "created library \(library.id) \"\(library.name)\"" + (library.folderID.map { " in folder \($0)" } ?? "")
        case .organized(let result):
            return organizedText(result)
        }
    }

    private static func importText(_ report: ImportReport) -> String {
        var lines = ["\(report.library): \(report.created) created, \(report.updated) updated, \(report.unchanged) unchanged"]
        lines += report.issues.map { "issue: \($0)" }
        lines += report.conflicts.map { "conflict: \($0)" }
        return lines.joined(separator: "\n")
    }

    /// The libraries with their folders, then the folders.
    private static func statusText(_ libraries: [LibrarySummary], folders: [FolderSummary]) -> String {
        var text = table(["LIBRARY", "FOLDER", "SCENES", "NAME"], libraries.map { [$0.id, $0.folderID ?? "-", "\($0.sceneCount)", $0.name] })
        if !folders.isEmpty {
            text += "\n" + table(["FOLDER", "LIBRARIES", "NAME"], folders.map { [$0.id, "\($0.libraryCount)", $0.name] })
        }
        return text
    }

    private static func organizedText(_ result: LibraryOrganized) -> String {
        switch result.action {
        case "movePage": return "moved page \(result.subject) to \(result.destination ?? "?") (\(result.scenes) scene(s))"
        case "deletePage": return "deleted page \(result.subject) (\(result.scenes) scene(s))"
        case "setFolder": return "library \(result.subject) is now in " + (result.destination.map { "folder \($0)" } ?? "no folder")
        default: return "deleted library \(result.subject)"
        }
    }

    private static func failureText(_ failure: ControlFailure) -> String {
        var lines = ["error [\(failure.code.rawValue)]: \(failure.message)", "fix: \(failure.fix)"]
        if let digest = failure.actualDigest { lines.append("current digest: \(digest)") }
        lines += failure.issues.map { "issue: \($0.description)" }
        return lines.joined(separator: "\n")
    }

    /// Left-aligned columns with two spaces between them; the last column is not padded.
    private static func table(_ headers: [String], _ rows: [[String]]) -> String {
        let all = [headers] + rows
        let widths = headers.indices.map { column in all.map { $0[column].count }.max() ?? 0 }
        return all.map { row in
            row.enumerated().map { column, cell in
                column == row.count - 1 ? cell : cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }.joined(separator: "\n")
    }
}
