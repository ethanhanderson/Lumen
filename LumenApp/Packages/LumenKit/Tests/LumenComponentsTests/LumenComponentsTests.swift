import Foundation
import LumenComponents
import LumenEngine
import Testing

/// The app's scene folder, found from this file so the test reads the real libraries.
private let librariesFolder = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Libraries")

/// Every `*.lumen.json` in `Libraries/`.
private func libraryScenes() -> [URL] {
    let files = FileManager.default.enumerator(at: librariesFolder, includingPropertiesForKeys: nil)
    var scenes: [URL] = []
    while let url = files?.nextObject() as? URL {
        if url.lastPathComponent.hasSuffix(".lumen.json") { scenes.append(url) }
    }
    return scenes.sorted { $0.path < $1.path }
}

@Suite("Scene format: app and engine decoders (real libraries, no mocks)")
struct SceneFormatTests {
    @Test("I-APP-SCN-2: every library scene decodes with the app type and the engine type")
    func librariesDecodeWithBothTypes() throws {
        let scenes = libraryScenes()
        #expect(scenes.count >= 30)
        for url in scenes {
            let data = try Data(contentsOf: url)
            #expect(throws: Never.self, "app: \(url.lastPathComponent)") { _ = try SceneStore.load(from: url) }
            #expect(throws: Never.self, "engine: \(url.lastPathComponent)") { _ = try LumenEngine.SceneDocument.decode(json: data) }
        }
    }

    /// Today's accept/reject table for files that one decoder accepts and the other rejects (CAVEATS C3).
    /// A change to either decoder that changes a row is a format change: update `Schemas/` and this table together.
    @Test("I-APP-SCN-2: accept/reject table", arguments: [
        (name: "no id", json: #"{"schemaVersion":1,"canvas":{"width":8,"height":8},"root":{"type":"SolidColor"}}"#, app: false, engine: true),
        (name: "no canvas", json: #"{"schemaVersion":1,"id":"a","root":{"type":"SolidColor"}}"#, app: false, engine: true),
        (name: "unknown ease", json: #"{"schemaVersion":1,"id":"a","canvas":{"width":8,"height":8},"root":{"type":"SolidColor","id":"s"},"timeline":{"tracks":[{"target":"s.opacity","keys":[{"t":0,"v":1,"ease":"bounce"}]}]}}"#, app: false, engine: false),
        (name: "schema 2", json: #"{"schemaVersion":2,"id":"a","canvas":{"width":8,"height":8},"root":{"type":"SolidColor"}}"#, app: false, engine: false),
        (name: "video kind", json: #"{"schemaVersion":1,"id":"a","meta":{"kind":"video"},"canvas":{"width":8,"height":8,"durationSeconds":10},"root":{"type":"SolidColor"}}"#, app: true, engine: true),
        (name: "audio block", json: #"{"schemaVersion":1,"id":"a","canvas":{"width":8,"height":8},"root":{"type":"SolidColor"},"audio":{"file":"talk.m4a","start":1,"end":9}}"#, app: true, engine: true),
        (name: "subtitles block", json: #"{"schemaVersion":1,"id":"a","canvas":{"width":8,"height":8},"root":{"type":"SolidColor"},"subtitles":{"file":"talk.srt"}}"#, app: true, engine: true),
        (name: "bezier ease key", json: #"{"schemaVersion":1,"id":"a","canvas":{"width":8,"height":8},"root":{"type":"SolidColor","id":"s"},"timeline":{"tracks":[{"target":"s.opacity","keys":[{"t":0,"v":0,"ease":"bezier","bezier":[0.4,0,0.2,1]},{"t":1,"v":1}]}]}}"#, app: true, engine: true),
        (name: "minimal valid", json: #"{"schemaVersion":1,"id":"a","canvas":{"width":8,"height":8},"root":{"type":"SolidColor"}}"#, app: true, engine: true),
    ])
    func acceptRejectTable(row: (name: String, json: String, app: Bool, engine: Bool)) {
        let data = Data(row.json.utf8)
        let app = (try? SceneStore.decoder().decode(LumenComponents.SceneDocument.self, from: data)) != nil
        let engine = (try? LumenEngine.SceneDocument.decode(json: data)) != nil
        #expect(app == row.app, "app, \(row.name)")
        #expect(engine == row.engine, "engine, \(row.name)")
    }

    @Test("I-APP-SCN-3: load then save keeps meta, timeline, and export.hide")
    func saveKeepsSceneData() throws {
        let withHide = try #require(libraryScenes().first { url in
            (try? SceneStore.load(from: url))?.export.video?.hide?.isEmpty == false
        })
        let original = try SceneStore.load(from: withHide)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).lumen.json")
        defer { try? FileManager.default.removeItem(at: copy) }
        try SceneStore.save(original, to: copy)
        let reloaded = try SceneStore.load(from: copy)
        #expect(reloaded == original)
        #expect(reloaded.export.video?.hide == original.export.video?.hide)
        // The engine reads the saved file too.
        #expect(throws: Never.self) { _ = try LumenEngine.SceneDocument.decode(json: Data(contentsOf: copy)) }
    }

    @Test("I-APP-SCN-3: subtitles survive save then load")
    func saveKeepsSubtitles() throws {
        let json = #"{"schemaVersion":1,"id":"a","canvas":{"width":8,"height":8},"root":{"type":"SolidColor"},"subtitles":{"file":"talk.srt"}}"#
        let scene = try SceneStore.decoder().decode(LumenComponents.SceneDocument.self, from: Data(json.utf8))
        #expect(scene.subtitles?.file == "talk.srt")
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).lumen.json")
        defer { try? FileManager.default.removeItem(at: copy) }
        try SceneStore.save(scene, to: copy)
        let reloaded = try SceneStore.load(from: copy)
        #expect(reloaded.subtitles == SceneSubtitles(file: "talk.srt"))
        #expect(reloaded == scene)
    }
}

@Suite("Libraries (real folders)")
struct LibraryTests {
    /// The design files and folders that the shipped `Libraries/` holds after the split of 2026-12-03 (I-APP-DB-4):
    /// folder `ncbf` with `ncbf-brand`, `ncbf-live`, `ncbf-sermons` (since 2026-12-14 `ncbf-sermon-videos` and since 2026-12-19 `ncbf-sermon-graphics`), and folder
    /// `examples` with `examples`.
    /// WAITS FOR THE DATA MOVE: it fails while `Libraries/` has the old layout (`ncbf` as one library).
    @Test("I-APP-LIB-2: the shipped libraries load with no error issues, in the folders of the split")
    func shippedLibrariesHaveNoErrors() {
        let found = LibraryLoader.discover(in: [librariesFolder])
        #expect(Set(found.libraries.map(\.id)) == ["ncbf-brand", "ncbf-live", "ncbf-sermons", "ncbf-sermon-videos", "ncbf-sermon-graphics", "examples"])
        #expect(Set(found.folders.map(\.id)) == ["ncbf", "examples"])
        #expect(found.issues.filter { $0.severity == .error }.map(\.description) == [])
        let folderOfLibrary = Dictionary(uniqueKeysWithValues: found.libraries.map { ($0.id, $0.folderID) })
        #expect(folderOfLibrary["ncbf-brand"] == "ncbf" && folderOfLibrary["ncbf-live"] == "ncbf" && folderOfLibrary["ncbf-sermons"] == "ncbf"
                && folderOfLibrary["ncbf-sermon-videos"] == "ncbf" && folderOfLibrary["ncbf-sermon-graphics"] == "ncbf")
        #expect(folderOfLibrary["examples"] == "examples")
    }

    @Test("I-APP-SCN-4: every library id, category id, and scene id is valid")
    func idsAreValid() {
        let found = LibraryLoader.discover(in: [librariesFolder])
        #expect(!found.libraries.isEmpty)
        for folder in found.folders { #expect(LibraryLoader.isValidID(folder.id), "\(folder.id)") }
        for library in found.libraries {
            #expect(LibraryLoader.isValidID(library.id), "\(library.id)")
            for category in library.categories {
                // `LibraryCategory.id` and `LibraryScene.id` are composite (`<library>/<category>/<scene>`).
                #expect(LibraryLoader.isValidID(category.manifest.id), "\(category.manifest.id)")
                for scene in category.scenes {
                    #expect(LibraryLoader.isValidID(scene.sceneID), "\(scene.sceneID)")
                    #expect(scene.fileURL?.lastPathComponent == "\(scene.sceneID).lumen.json", "\(String(describing: scene.fileURL?.lastPathComponent))")
                }
            }
        }
    }

    /// The rule behind the counts of the split (98 scenes: 85 in the NCBF folder, 13 in `examples`), stated for any layout: every
    /// scene file under `Libraries/` is loaded by the loader exactly once, and no scene id is used twice in one library.
    @Test("every scene file under Libraries/ is loaded once, whatever the layout")
    func everySceneFileIsLoadedOnce() {
        let found = LibraryLoader.discover(in: [librariesFolder])
        let loaded = found.libraries.flatMap { $0.categories.flatMap { $0.scenes.compactMap { $0.fileURL?.standardizedFileURL.path } } }
        #expect(Set(loaded).count == loaded.count)
        #expect(Set(loaded) == Set(libraryScenes().map { $0.standardizedFileURL.path }))
    }

    /// The literal counts of the shipped layout.
    @Test("the shipped libraries hold 816 scenes: 803 in the NCBF folder and 13 examples")
    func shippedSceneCounts() {
        let found = LibraryLoader.discover(in: [librariesFolder])
        func count(_ folder: String) -> Int { found.libraries.filter { $0.folderID == folder }.reduce(0) { $0 + $1.sceneCount } }
        #expect(count("ncbf") == 803)
        #expect(count("examples") == 13)
        #expect(found.libraries.reduce(0) { $0 + $1.sceneCount } == 816)
        let pages = Dictionary(uniqueKeysWithValues: found.libraries.flatMap { library in library.categories.map { ("\(library.id)/\($0.manifest.id)", $0.scenes.count) } })
        #expect(pages["ncbf-brand/social"] == 5 && pages["ncbf-live/live"] == 4 && pages["ncbf-live/overlays"] == 4 && pages["ncbf-live/services"] == 6 && pages["ncbf-live/thumbnails"] == 2)
        #expect(pages["ncbf-sermons/covers"] == 39 && pages.keys.filter { $0.hasPrefix("ncbf-sermons/series-") }.count == 39)
    }
}

@Suite("SceneTimeline editing")
struct SceneTimelineTests {
    private func timeline(_ keys: [(Double, Double)]) -> LumenComponents.SceneTimeline {
        LumenComponents.SceneTimeline(tracks: [LumenComponents.TimelineTrack(target: "s.opacity", keys: keys.map { LumenComponents.TimelineKey(t: $0.0, v: $0.1) })])
    }

    @Test("setKey creates the track and keeps keys sorted (I-APP-SCN-4)")
    func setKeyCreatesAndSorts() {
        var tl = LumenComponents.SceneTimeline()
        tl.setKey(target: "s.opacity", t: 2, v: 1, ease: nil)
        tl.setKey(target: "s.opacity", t: 0.5, v: 0, ease: .smooth)
        #expect(tl.track(for: "s.opacity")?.keys?.map(\.t) == [0.5, 2])
        #expect(tl.track(for: "s.opacity")?.keys?.first?.ease == .smooth)
    }

    @Test("setKey replaces a key within 1e-6 s")
    func setKeyReplacesNearKey() {
        var tl = timeline([(1, 0)])
        tl.setKey(target: "s.opacity", t: 1 + 1e-7, v: 5, ease: nil)
        #expect(tl.track(for: "s.opacity")?.keys?.count == 1)
        #expect(tl.track(for: "s.opacity")?.keys?.first?.v == 5)
    }

    @Test("moveKey keeps keys sorted and replaces a key at the target time")
    func moveKeySortsAndReplaces() {
        var tl = timeline([(0, 0), (1, 1), (2, 2)])
        tl.moveKey(target: "s.opacity", from: 0, to: 3)
        #expect(tl.track(for: "s.opacity")?.keys?.map(\.t) == [1, 2, 3])
        tl.moveKey(target: "s.opacity", from: 1, to: 2)
        #expect(tl.track(for: "s.opacity")?.keys?.map(\.t) == [2, 3])
        #expect(tl.track(for: "s.opacity")?.keys?.first?.v == 1)
        let before = tl
        tl.moveKey(target: "s.opacity", from: 9, to: 4)
        #expect(tl == before)
    }

    @Test("removeKey removes a track left empty")
    func removeKeyDropsEmptyTrack() {
        var tl = timeline([(0, 0), (1, 1)])
        tl.removeKey(target: "s.opacity", at: 0)
        #expect(tl.track(for: "s.opacity")?.keys?.count == 1)
        tl.removeKey(target: "s.opacity", at: 1)
        #expect(tl.track(for: "s.opacity") == nil)
    }

    @Test("value: linear keys, hold before and after, loop, wave")
    func valueEvaluates() {
        var tl = timeline([(1, 0), (3, 10)])
        #expect(tl.value(of: "s.opacity", at: 0) == 0)
        #expect(tl.value(of: "s.opacity", at: 2) == 5)
        #expect(tl.value(of: "s.opacity", at: 9) == 10)
        #expect(tl.value(of: "missing.x", at: 0) == nil)
        tl.tracks[0].loop = 4
        #expect(tl.value(of: "s.opacity", at: 6) == 5)
        tl.tracks.append(LumenComponents.TimelineTrack(target: "w.x", wave: LumenComponents.TimelineWave(shape: .sin, base: 1, amplitude: 2, rate: 1, max: 2)))
        #expect(tl.value(of: "w.x", at: 0) == 1)
        #expect(tl.value(of: "w.x", at: Double.pi / 2) == 2)
    }

    @Test("value: every ease runs from the first value to the second at its ends")
    func easesHitEnds() {
        for ease in LumenComponents.TimelineKey.Ease.allCases {
            let key = LumenComponents.TimelineKey(t: 0, v: 0, ease: ease)
            let tl = LumenComponents.SceneTimeline(tracks: [LumenComponents.TimelineTrack(target: "s.x", keys: [key, LumenComponents.TimelineKey(t: 1, v: 1)])])
            #expect(tl.value(of: "s.x", at: 0) == 0, "\(ease)")
            #expect(tl.value(of: "s.x", at: 1) == 1, "\(ease)")
        }
    }

    @Test("duration is the last key time over all tracks")
    func durationIsLastKey() {
        var tl = timeline([(0, 0), (4, 1)])
        tl.tracks.append(LumenComponents.TimelineTrack(target: "t.x", keys: [LumenComponents.TimelineKey(t: 7, v: 0)]))
        #expect(tl.duration == 7)
        #expect(LumenComponents.SceneTimeline().duration == 0)
    }

    @Test("I-APP-SCN-3: a timeline with markers, bezier and audio drive survives encode then decode")
    func timelineRoundTrips() throws {
        let tl = LumenComponents.SceneTimeline(
            tracks: [
                LumenComponents.TimelineTrack(target: "s.opacity", keys: [LumenComponents.TimelineKey(t: 0, v: 0, ease: .bezier, bezier: [0.4, 0, 0.2, 1])]),
                LumenComponents.TimelineTrack(target: "s.scale", audio: LumenComponents.TimelineAudioDrive(band: .low, base: 1, gain: 0.5, max: 2)),
            ],
            markers: [LumenComponents.TimelineMarker(name: "intro", t: 1)]
        )
        let data = try JSONEncoder().encode(tl)
        #expect(try JSONDecoder().decode(LumenComponents.SceneTimeline.self, from: data) == tl)
    }

    private func two(_ ease: LumenComponents.TimelineKey.Ease, bezier: [Double]? = nil) -> LumenComponents.SceneTimeline {
        LumenComponents.SceneTimeline(tracks: [LumenComponents.TimelineTrack(target: "s.x", keys: [
            LumenComponents.TimelineKey(t: 0, v: 0, ease: ease, bezier: bezier), LumenComponents.TimelineKey(t: 1, v: 1)])])
    }

    @Test("value: bezier default curve is the CSS ease; linear bezier is the identity")
    func bezierCurves() throws {
        let mid = try #require(two(.bezier).value(of: "s.x", at: 0.5))
        #expect(abs(mid - 0.8024) < 0.001)
        let lin = try #require(two(.bezier, bezier: [0, 0, 1, 1]).value(of: "s.x", at: 0.3))
        #expect(abs(lin - 0.3) < 1e-5)
    }

    @Test("value: back overshoots above 1 mid-segment; spring overshoots then ends at 1")
    func overshoot() throws {
        #expect(try #require(two(.back).value(of: "s.x", at: 0.85)) > 1)
        let spring = (1...99).compactMap { two(.spring).value(of: "s.x", at: Double($0) / 100) }
        #expect(spring.contains { $0 > 1 })
        #expect(two(.spring).value(of: "s.x", at: 1) == 1)
    }
}


@Suite("Track labels")
struct TrackLabelsTests {
    @Test("property labels", arguments: [
        (path: "shape.rotY", label: "Shape Rotation Y"),
        (path: "center.x", label: "Center X"),
        (path: "wipe.position", label: "Wipe Position"),
        (path: "opacity", label: "Opacity"),
        (path: "tintIntensity", label: "Tint Intensity"),
        (path: "fooBar", label: "Foo Bar"),
    ])
    func propertyLabels(row: (path: String, label: String)) {
        #expect(TrackLabels.property(row.path) == row.label)
    }

    @Test("node and sharedPrefix, including the edge cases")
    func nodeAndPrefix() {
        #expect(TrackLabels.node(id: "sv-mark-0", prefix: "sv-") == "Mark 0")
        #expect(TrackLabels.node(id: "sv-", prefix: "sv-") == "Sv")
        #expect(TrackLabels.node(id: "photo_layer", prefix: "") == "Photo Layer")
        #expect(TrackLabels.sharedPrefix(of: ["sv-wipe", "sv-mark-0"]) == "sv-")
        #expect(TrackLabels.sharedPrefix(of: ["sv-wipe"]) == "")
        #expect(TrackLabels.sharedPrefix(of: ["sv-wipe", "sv"]) == "")
        #expect(TrackLabels.sharedPrefix(of: ["sv-a", "sv-a"]) == "sv-")
        #expect(TrackLabels.sharedPrefix(of: ["a-x", "b-y"]) == "")
        #expect(TrackLabels.target("sv-card.opacity", prefix: "sv-") == "Card \u{00B7} Opacity")
    }

    @Test("componentType splits at camelCase humps")
    func componentTypeSplits() {
        #expect(TrackLabels.componentType("AudioSpectrum") == "Audio Spectrum")
    }

    @Test("every track target in every library scene has a known property path")
    func libraryTargetsAreKnown() throws {
        var count = 0
        for url in libraryScenes() {
            let scene = try SceneStore.load(from: url)
            for track in scene.timeline?.tracks ?? [] {
                let path = String(track.target.drop { $0 != "." }.dropFirst())
                count += 1
                #expect(TrackLabels.isKnown(path), "\(url.lastPathComponent): \(track.target)")
            }
        }
        #expect(count > 0)
    }

    @Test("componentTypes finds every node and every filter of every library scene")
    func componentTypesWalksTree() throws {
        func walk(_ node: LumenComponents.SceneNode, into expected: inout [String: String], filters: inout Int) {
            expected[node.id ?? ""] = node.type
            for filter in node.filters ?? [] {
                filters += 1
                walk(filter, into: &expected, filters: &filters)
            }
            for child in node.children { walk(child, into: &expected, filters: &filters) }
        }
        var filterCount = 0
        for url in libraryScenes() {
            let scene = try SceneStore.load(from: url)
            var expected: [String: String] = [:]
            walk(scene.root, into: &expected, filters: &filterCount)
            expected[""] = nil
            let found = TrackLabels.componentTypes(in: scene.root)
            for (id, type) in expected { #expect(found[id] == type, "\(url.lastPathComponent): \(id)") }
        }
        // At least one shipped scene has a filter, so the walk under a filter list is exercised.
        #expect(filterCount > 0)
    }
}


private func cue(_ start: Double, _ end: Double, _ text: String) -> SubtitleCue {
    SubtitleCue(start: start, end: end, text: text)
}

@Suite("Subtitles")
struct SubtitlesTests {
    @Test("SRT with CRLF and a BOM")
    func srtCRLFAndBOM() throws {
        let text = "\u{FEFF}1\r\n00:00:01,500 --> 00:00:03,000\r\nHello\r\nworld\r\n\r\n2\r\n01:02:03,004 --> 01:02:05,000\r\n<i>Second</i>\r\n"
        let track = try SubtitleTrack.parse(text)
        #expect(track.cues == [cue(1.5, 3, "Hello\nworld"), cue(3723.004, 3725, "Second")])
    }

    @Test("WebVTT: header, identifier, settings, NOTE and STYLE blocks, tags")
    func webVTT() throws {
        let text = """
        WEBVTT - a title

        STYLE
        ::cue { color: red }

        NOTE this is a comment
        over two lines

        intro
        00:01.000 --> 00:02.500 align:center line:90%
        <c.yellow>Hi</c> <b>there</b>

        01:00:00.000 --> 01:00:01.000
        Late
        """
        let track = try SubtitleTrack.parse(text)
        #expect(track.cues == [cue(1, 2.5, "Hi there"), cue(3600, 3601, "Late")])
    }

    @Test("badTiming reports the 1-based line of the timing line", arguments: [
        (text: "1\n00:00:01,000 -> 00:00:02,000\nHi\n", line: 2),
        (text: "1\n00:00:01,000 --> 00:00:02,000\nA\n\n2\n00:00:03,000 --> nope\nB\n", line: 6),
        (text: "WEBVTT\n\n00:01.000 --> 1:2:3:4\nHi\n", line: 3),
    ])
    func badTiming(row: (text: String, line: Int)) {
        #expect(throws: SubtitleFormatError.badTiming(line: row.line)) { try SubtitleTrack.parse(row.text) }
    }

    @Test("empty files throw empty", arguments: ["", "\n\n", "WEBVTT\n", "WEBVTT\n\nNOTE nothing\n"])
    func emptyFiles(text: String) {
        #expect(throws: SubtitleFormatError.empty) { try SubtitleTrack.parse(text) }
    }

    @Test("init sorts by start and drops empty or non-positive cues")
    func initNormalizes() {
        let track = SubtitleTrack(cues: [cue(5, 6, "b"), cue(1, 2, "a"), cue(3, 3, "zero"), cue(4, 5, "")])
        #expect(track.cues == [cue(1, 2, "a"), cue(5, 6, "b")])
    }

    @Test("I-APP-SUB-1: parse(srt()) gives the same cues")
    func srtRoundTrip() throws {
        let track = SubtitleTrack(cues: [cue(0, 1.234, "One"), cue(3723.5, 3724.001, "Two\nlines")])
        let text = track.srt()
        #expect(text == "1\n00:00:00,000 --> 00:00:01,234\nOne\n\n2\n01:02:03,500 --> 01:02:04,001\nTwo\nlines\n\n")
        #expect(try SubtitleTrack.parse(text) == track)
    }

    @Test("cue(at:) includes start, excludes end, and returns nil in gaps")
    func cueAtBounds() {
        let track = SubtitleTrack(cues: [cue(1, 2, "a"), cue(4, 5, "b")])
        #expect(track.cue(at: 1)?.text == "a")
        #expect(track.cue(at: 1.999)?.text == "a")
        #expect(track.cue(at: 2) == nil)
        #expect(track.cue(at: 3) == nil)
        #expect(track.cue(at: 0.5) == nil)
        #expect(track.cue(at: 4.5)?.text == "b")
        #expect(track.cue(at: 5) == nil)
        #expect(SubtitleTrack(cues: []).cue(at: 1) == nil)
    }

    @Test("cue(at:) with overlapping cues returns the last that covers")
    func cueAtOverlap() {
        let track = SubtitleTrack(cues: [cue(0, 10, "long"), cue(2, 3, "short")])
        #expect(track.cue(at: 2.5)?.text == "short")
        #expect(track.cue(at: 5)?.text == "long")
        #expect(track.cue(at: 10) == nil)
    }

    @Test("I-APP-SUB-1: clipped cuts both edges and drops outside cues")
    func clippedCuts() {
        let track = SubtitleTrack(cues: [cue(0, 1, "before"), cue(1, 4, "left"), cue(5, 6, "inside"), cue(8, 12, "right"), cue(10, 11, "after"), cue(2, 20, "both")])
        let clipped = track.clipped(to: 2...10)
        #expect(clipped.cues == [cue(2, 4, "left"), cue(2, 10, "both"), cue(5, 6, "inside"), cue(8, 10, "right")])
        #expect(clipped.cues.allSatisfy { $0.start >= 2 && $0.end <= 10 })
        #expect(track.clipped(to: 100...200).cues.isEmpty)
    }
}

@Suite("Subtitle segmenter")
struct SubtitleSegmenterTests {
    /// Words one second apart, each lasting 0.5 s.
    private func words(_ texts: [String], step: Double = 1, from start: Double = 0) -> [TimedWord] {
        texts.enumerated().map { TimedWord(text: $1, start: start + Double($0) * step, end: start + Double($0) * step + 0.5) }
    }

    private func joined(_ cues: [SubtitleCue]) -> String {
        cues.map { $0.text.replacingOccurrences(of: "\n", with: " ") }.joined(separator: " ")
    }

    @Test("line length and max lines")
    func lineRules() {
        let input = words(["aaaa", "bbbb", "cccc", "dddd", "eeee", "ffff"], step: 0.1)
        let cues = SubtitleSegmenter.cues(from: input, maxLineLength: 9, maxLines: 2)
        #expect(cues.map(\.text) == ["aaaa bbbb\ncccc dddd", "eeee ffff"])
        #expect(cues.allSatisfy { $0.text.split(separator: "\n").count <= 2 && $0.text.split(separator: "\n").allSatisfy { $0.count <= 9 } })
    }

    @Test("a word longer than the line stays whole on its own line")
    func longWord() {
        let cues = SubtitleSegmenter.cues(from: words(["a", "extraordinarily", "b"], step: 0.1), maxLineLength: 5)
        #expect(cues.map(\.text) == ["a\nextraordinarily"] + ["b"])
    }

    @Test("max duration starts a new cue")
    func maxDuration() {
        let cues = SubtitleSegmenter.cues(from: words(["a", "b", "c", "d", "e", "f"]), maxDuration: 3)
        #expect(cues.map(\.text) == ["a b c", "d e f"])
        #expect(cues.allSatisfy { $0.end - $0.start <= 3 })
    }

    @Test("a pause longer than pauseGap starts a new cue")
    func pauseGap() {
        let input = words(["a", "b"], step: 0.6) + words(["c"], from: 5)
        let cues = SubtitleSegmenter.cues(from: input, pauseGap: 0.8)
        #expect(cues.map(\.text) == ["a b", "c"])
    }

    @Test("a sentence end splits only after 3 words")
    func sentenceEnd() {
        let cues = SubtitleSegmenter.cues(from: words(["No.", "Yes", "it", "is.", "Really?", "Ok"], step: 0.1))
        #expect(cues.map(\.text) == ["No. Yes it is.", "Really? Ok"])
    }

    @Test("a cue runs from its first word start to its last word end")
    func cueTimes() {
        let cues = SubtitleSegmenter.cues(from: words(["a", "b", "c"]))
        #expect(cues == [cue(0, 2.5, "a b c")])
    }

    @Test("no word is lost and the order is kept", arguments: [6, 12, 42])
    func keepsAllWords(lineLength: Int) {
        let texts = (0..<60).map { "w\($0)" + String(repeating: "x", count: $0 % 7) } .enumerated().map { $0.offset % 11 == 10 ? $0.element + "." : $0.element }
        let cues = SubtitleSegmenter.cues(from: words(texts, step: 0.45), maxLineLength: lineLength)
        #expect(joined(cues) == texts.joined(separator: " "))
        #expect(SubtitleSegmenter.cues(from: [], maxLineLength: lineLength).isEmpty)
    }
}

@Suite("Playback rate")
struct PlaybackRateTests {
    @Test("labels", arguments: [(0.5, "0.5\u{00D7}"), (0.75, "0.75\u{00D7}"), (1.0, "1\u{00D7}"), (1.25, "1.25\u{00D7}"), (1.5, "1.5\u{00D7}"), (2.0, "2\u{00D7}")])
    func labels(row: (rate: Double, label: String)) {
        #expect(PlaybackRate.label(row.rate) == row.label)
    }

    @Test("clamped gives the nearest choice", arguments: [(0.1, 0.5), (0.6, 0.5), (0.7, 0.75), (1.0, 1.0), (1.4, 1.5), (3.0, 2.0), (-1.0, 0.5)])
    func clamped(row: (input: Double, result: Double)) {
        #expect(PlaybackRate.clamped(row.input) == row.result)
        #expect(PlaybackRate.choices.contains(PlaybackRate.clamped(row.input)))
    }

    @Test("mediaTime advances with the rate")
    func mediaTime() {
        #expect(PlaybackRate.mediaTime(anchorMedia: 10, anchorHost: 100, host: 104, rate: 1.5) == 16)
        #expect(PlaybackRate.mediaTime(anchorMedia: 10, anchorHost: 100, host: 100, rate: 2) == 10)
        #expect(PlaybackRate.mediaTime(anchorMedia: 10, anchorHost: 100, host: 104, rate: 0.5) == 12)
    }
}
