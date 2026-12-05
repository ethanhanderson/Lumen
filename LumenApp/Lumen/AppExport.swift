import Foundation
import LumenComponents
import LumenEngine
import LumenExport
import UniformTypeIdentifiers

/// What the file is for. The sheet shows these names. The app maps each one to a file type.
enum ExportDelivery: String, CaseIterable, Identifiable {
    case web
    case live
    case archive
    case transparency

    var id: String { rawValue }

    var title: String {
        switch self {
        case .web: "Web"
        case .live: "Live streaming"
        case .archive: "Archive"
        case .transparency: "Transparency"
        }
    }
}

/// App state → `LumenExport`. Frames go from the GPU to the file with no CPU pixel loops.
enum AppExport {
    /// The scene the export renders, with its asset folder: a library scene's file or its stored JSON (live edits apply
    /// on top), or the open document as JSON.
    static func source(document: LumenComponents.SceneDocument, libraryScene: LibraryScene?, assetDirectory: URL?) throws -> SceneSource {
        if let libraryScene {
            // A store scene has no file: its document is the truth (it holds the values of the live edits too).
            if libraryScene.fileURL == nil {
                return .json(try SceneStore.encoder().encode(document), assetDirectory: libraryScene.assetDirectory)
            }
            // A timeline edit that is not committed yet is in the document, not in the scene: export the document then.
            if document.timeline != libraryScene.document.timeline {
                return .json(try SceneStore.encoder().encode(document), assetDirectory: libraryScene.assetDirectory)
            }
            if let file = libraryScene.fileURL {
                return .file(file, assetDirectory: libraryScene.assetDirectory)
            }
            return .json(libraryScene.encoded, assetDirectory: libraryScene.assetDirectory)
        }
        return .json(try SceneStore.encoder().encode(document), assetDirectory: assetDirectory)
    }

    /// The file of a scene's `audio` block: absolute and `~` paths stay, a relative one resolves in the asset folder.
    static func audioURL(file: String, assetDirectory: URL?) -> URL {
        let expanded = (file as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        return (assetDirectory ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            .appendingPathComponent(expanded)
    }

    /// The audio track of a video export, or nil when no audio is loaded.
    static func audioTrack(url: URL?, start: Double, end: Double?) -> AudioTrackSpec? {
        url.map { AudioTrackSpec(url: $0, start: start, end: end) }
    }

    /// Writes the subtitles of a video export as `<video name>.srt` next to `videoURL`, cut to
    /// `0...duration` (I-APP-SUB-1). Replaces an older file of that name.
    /// - Returns: the sidecar URL.
    static func writeSubtitleSidecar(_ track: SubtitleTrack, videoURL: URL, duration: Double) throws -> URL {
        let url = videoURL.deletingPathExtension().appendingPathExtension("srt")
        let text = track.clipped(to: 0...max(duration, 0)).srt()
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    static func edits(_ edits: [LiveParameterEdit]) -> [SceneEdit] {
        edits.compactMap { edit in
            guard let data = try? JSONEncoder().encode(edit.value),
                  let value = try? JSONDecoder().decode(LumenEngine.JSONValue.self, from: data) else { return nil }
            return SceneEdit(name: edit.name, value: value, nodeID: edit.nodeID)
        }
    }

    /// Opacity 0 on each node: the scene's `export.video.hide` list, applied to the export only (I-APP-EXP-1).
    static func hideEdits(_ nodeIDs: [String]) -> [SceneEdit] {
        SceneEdit.hide(nodeIDs)
    }

    static func contentType(_ format: StillFormat) -> UTType {
        switch format {
        case .png8, .png16: return .png
        case .tiff16, .tiff16f: return .tiff
        case .exrHalf: return UTType("com.ilm.openexr-image") ?? .data
        case .heif10: return .heic
        case .jpeg: return .jpeg
        }
    }

    static func fileExtension(_ format: StillFormat) -> String {
        contentType(format).preferredFilenameExtension ?? "png"
    }

    static func title(_ format: StillFormat) -> String {
        switch format {
        case .png8: return "PNG, 8-bit"
        case .png16: return "PNG, 16-bit"
        case .tiff16: return "TIFF, 16-bit"
        case .tiff16f: return "TIFF, 16-bit float"
        case .exrHalf: return "OpenEXR, half float"
        case .heif10: return "HEIF, 10-bit"
        case .jpeg: return "JPEG"
        }
    }

    static func title(_ codec: VideoJob.Codec) -> String {
        switch codec {
        case .prores422Proxy: return "ProRes 422 Proxy"
        case .prores422LT: return "ProRes 422 LT"
        case .prores422: return "ProRes 422"
        case .prores422HQ: return "ProRes 422 HQ"
        case .prores4444: return "ProRes 4444"
        case .prores4444XQ: return "ProRes 4444 XQ"
        case .hevc10: return "HEVC, 10-bit"
        case .hevcAlpha: return "HEVC with alpha"
        case .h264: return "H.264"
        }
    }

    static func title(_ color: StillColor) -> String {
        switch color {
        case .displayP3: return "Display P3"
        case .sRGB: return "sRGB"
        case .linearDisplayP3: return "Linear Display P3"
        }
    }

    static func title(_ color: VideoJob.ColorMode) -> String {
        switch color {
        case .sdrP3: return "SDR, Display P3"
        case .sdrRec709: return "SDR, Rec. 709"
        case .hlg: return "HDR, HLG"
        case .pq: return "HDR, PQ"
        }
    }

    static func message(_ error: Error) -> String {
        (error as? ExportError)?.description ?? error.localizedDescription
    }
}
