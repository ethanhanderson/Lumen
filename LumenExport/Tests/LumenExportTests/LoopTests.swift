import CoreMedia
import LumenEngine
import Testing
@testable import LumenExport

@Suite("Frame clock")
struct FrameClockTests {
    @Test func wholeFpsIsExact() throws {
        let clock = try FrameClock(fps: 30)
        #expect(clock.time(of: 1260) == CMTime(seconds: 42, preferredTimescale: 1))
        #expect(clock.time(of: 1) == CMTime(value: 1000, timescale: 30000))
        #expect(clock.seconds(of: 1260) == 42)
    }

    @Test func ntscRatesUseA1001Denominator() throws {
        let clock = try FrameClock(fps: 29.97)
        #expect(clock.time(of: 30000) == CMTime(value: 30_030_000, timescale: 30000))
        #expect(abs(clock.fps - 29.97) < 0.001)
    }

    @Test func refusesNonsenseRates() {
        #expect(throws: ExportError.self) { try FrameClock(fps: 0) }
        #expect(throws: ExportError.self) { try FrameClock(fps: 12.5) }
        #expect(throws: ExportError.self) { try FrameClock(fps: 500) }
    }
}

@Suite("Loop analysis")
struct LoopAnalysisTests {
    @Test func rotationSceneLoopsSeamlessly() throws {
        for name in ["loop-42s", "loop-33.6s"] {
            let loop = try LoopAnalyzer.analyze(fixtureScene(name).document())
            #expect(loop.isSeamless, "\(name): \(loop.issues)")
        }
        #expect(try LoopAnalyzer.analyze(fixtureScene("loop-42s").document()).duration == 42)
        #expect(try LoopAnalyzer.analyze(fixtureScene("loop-33.6s").document()).duration == 33.6)
    }

    @Test func frameCountNeedsAWholeNumberOfFrames() throws {
        let loop = LoopSpec(duration: 33.6, issues: [])
        #expect(loop.frameCount(fps: 30) == 1008)
        #expect(loop.frameCount(fps: 24) == 806 || loop.frameCount(fps: 24) == nil)
        #expect(LoopSpec(duration: 42, issues: []).frameCount(fps: 29.97) == nil)
    }

    @Test func clockScenesAreNotLoops() {
        for name in ["clock", "no-timeline"] {
            #expect(throws: ExportError.self) { try LoopAnalyzer.analyze(fixtureScene(name).document()) }
        }
    }

    @Test func aWaveThatDoesNotCloseIsReported() throws {
        var document = try fixtureScene("loop-42s").document()
        var tracks = document.timeline?.tracks ?? []
        let index = try #require(tracks.firstIndex { $0.wave != nil })
        tracks[index].wave?.rate = 0.07 // 0.47 turns in 42 s
        document.timeline = SceneTimeline(tracks: tracks)
        let loop = try LoopAnalyzer.analyze(document)
        #expect(!loop.isSeamless)
        #expect(loop.issues.contains { $0.target == tracks[index].target })
    }

    @Test func lcmOfPeriods() {
        #expect(LoopAnalyzer.lcm(of: [42, 42]) == 42)
        #expect(LoopAnalyzer.lcm(of: [8.4, 42]) == 42)
        #expect(LoopAnalyzer.lcm(of: [6, 4]) == 12)
        #expect(LoopAnalyzer.lcm(of: []) == nil)
    }
}

/// A pinned scene in `Tests/LumenExportTests/Fixtures`. App library edits do not change it.
func fixtureScene(_ name: String) -> SceneSource {
    .file(URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name).lumen.json"))
}

/// The Lumen libraries root (`LumenApp/Libraries`), found from this source file.
let lumenLibrariesRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("LumenApp/Libraries", isDirectory: true)

/// Every library directory `Libraries/<folder>/<library>` that has a `library.json`, sorted by path.
func lumenLibraryDirectories() -> [URL] {
    let fm = FileManager.default
    let folders = (try? fm.contentsOfDirectory(at: lumenLibrariesRoot, includingPropertiesForKeys: nil)) ?? []
    return folders.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
        .filter { fm.fileExists(atPath: $0.appendingPathComponent("library.json").path) }
        .sorted { $0.path < $1.path }
}

/// A scene file of the app libraries, found by scene id across all libraries (`LumenApp/Libraries/<folder>/<library>`),
/// with its asset folder `<library>/assets/<assets.folder or id>`. The engine holds no scenes.
/// A missing scene gives a path that does not exist, so the export fails loudly.
func libraryScene(_ id: String) -> SceneSource {
    let fm = FileManager.default
    for library in lumenLibraryDirectories() {
        let categories = library.appendingPathComponent("categories")
        for category in (try? fm.contentsOfDirectory(at: categories, includingPropertiesForKeys: nil)) ?? [] {
            let url = category.appendingPathComponent("scenes/\(id).lumen.json")
            guard fm.fileExists(atPath: url.path) else { continue }
            let object = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let folder = (object?["assets"] as? [String: Any])?["folder"] as? String ?? id
            return .file(url, assetDirectory: library.appendingPathComponent("assets/\(folder)"))
        }
    }
    return .file(lumenLibrariesRoot.appendingPathComponent("missing/\(id).lumen.json"))
}
