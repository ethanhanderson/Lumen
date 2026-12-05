import Foundation
import LumenEngine
import Testing
@testable import LumenExport

/// A 1 second loop: a solid colour whose hue-like channel ramps 0 → 1 → 0 and a wave of one whole turn.
private func loopScene(closing: Bool) -> Data {
    let end = closing ? 0.0 : 1.0
    return Data("""
    {"schemaVersion":1,"canvas":{"width":64,"height":64,"fps":30,"durationSeconds":1.0,"colorSpace":"p3-linear","toneMapping":"linear"},
     "root":{"type":"Group","id":"root","children":[
       {"type":"SolidColor","id":"ground","props":{"color":"#204060"}},
       {"type":"Saturation","id":"tone","props":{"intensity":1},"children":[{"type":"SolidColor","id":"sky","props":{"color":"#80a0ff"}}]}]},
     "timeline":{"tracks":[
       {"target":"tone.intensity","loop":1.0,"keys":[{"t":0,"v":0,"ease":"linear"},{"t":0.5,"v":1,"ease":"linear"},{"t":1.0,"v":\(end)}]}]}}
    """.utf8)
}

private func temporaryURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("LumenExportTests-\(UUID().uuidString)-\(name)")
}

@Suite("Export", .serialized)
struct ExportTests {
    @Test func stillWritesTheExactSize() async throws {
        let url = temporaryURL("still.png")
        defer { try? FileManager.default.removeItem(at: url) }
        let report = try await StillExporter.export(StillJob(scene: libraryScene("youtube"), output: url, width: 320, height: 180))
        #expect(report.width == 320 && report.height == 180)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(throws: ExportError.self) { _ = try StillJob(scene: libraryScene("youtube"), output: url, time: -1).validatedTime() }
    }

    @Test func aClosedLoopExportsAndVerifies() async throws {
        let scene = temporaryURL("loop.json"), movie = temporaryURL("loop.mov")
        defer { try? FileManager.default.removeItem(at: scene); try? FileManager.default.removeItem(at: movie) }
        try loopScene(closing: true).write(to: scene)
        let report = try await VideoExporter.export(VideoJob(scene: .file(scene), output: movie, width: 64, height: 64, fps: 30, range: .loop))
        #expect(report.frames == 30 && report.duration == 1)
        #expect(report.loop?.isSeamless == true)
        let check = try await SeamVerifier.verify(movie, expectedFrames: 30, fps: 30, width: 64, height: 64, window: 10)
        #expect(check.container.frames == 30 && check.container.presentationTimesExact)
        #expect(check.container.colorPrimaries == "P3_D65" && check.container.transferFunction == "ITU_R_709_2")
        #expect(check.passed, "\(check.problems)")
    }

    @Test func aTrackThatDoesNotCloseIsRefusedBeforeRendering() async throws {
        let scene = temporaryURL("open.json"), movie = temporaryURL("open.mov")
        defer { try? FileManager.default.removeItem(at: scene) }
        try loopScene(closing: false).write(to: scene)
        await #expect(throws: ExportError.self) {
            _ = try await VideoExporter.export(VideoJob(scene: .file(scene), output: movie, width: 64, height: 64, range: .loop))
        }
        #expect(!FileManager.default.fileExists(atPath: movie.path))
    }

    @Test func aLoopThatIsNotWholeFramesIsRefused() async throws {
        let scene = temporaryURL("ntsc.json"), movie = temporaryURL("ntsc.mov")
        defer { try? FileManager.default.removeItem(at: scene) }
        try loopScene(closing: true).write(to: scene)
        await #expect(throws: ExportError.self) {
            _ = try await VideoExporter.export(VideoJob(scene: .file(scene), output: movie, width: 64, height: 64, fps: 29.97, range: .loop))
        }
    }

    @Test func cancellingLeavesNoFile() async throws {
        let scene = temporaryURL("cancel.json"), movie = temporaryURL("cancel.mov")
        defer { try? FileManager.default.removeItem(at: scene) }
        try loopScene(closing: true).write(to: scene)
        let task = Task { try await VideoExporter.export(VideoJob(scene: .file(scene), output: movie, width: 64, height: 64, range: .seconds(start: 0, end: 600))) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: ExportError.cancelled) { _ = try await task.value }
        #expect(!FileManager.default.fileExists(atPath: movie.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: movie.deletingLastPathComponent().path).filter { $0.contains(movie.lastPathComponent) }
        #expect(leftovers.isEmpty)
    }
}
