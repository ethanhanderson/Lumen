import Foundation
import Synchronization

/// The NCBF logo as live `Text` nodes, set as the Logo Package specification sets it (I-APP-LOGO-1).
///
/// The logo is never an image in a scene: live text takes any colour and any shader effect. The spec is
/// `Fixtures/logo/Specifications.txt` (a copy of the Logo Package file); the reference pictures are
/// `Fixtures/logo/*@2x.png` (white ink, transparent). Fraunces variable, opsz 144, SOFT 0, WONK 1.
/// The ink of each run is measured with the export engine itself, so the nodes place the ink where the engine draws it.
public enum NCBFLogo {
    /// The lockups of the Logo Package (section 4 of the spec).
    public enum Lockup: String, CaseIterable, Sendable {
        /// "New Covenant" over "Bible Fellowship" (4.1).
        case wordmarkStacked = "ncbf-wordmark-stacked"
        /// "New Covenant Bible Fellowship" on one line (4.2).
        case wordmarkHorizontal = "ncbf-wordmark-horizontal"
        /// "NCBF" on one line (4.4).
        case lettermark = "ncbf-lettermark-ncbf"
        /// "NC" over "BF" (4.3).
        case lettermarkStacked = "ncbf-lettermark-nc-bf"
        /// Roman "N" and italic "c" (4.5).
        case lettermarkNc = "ncbf-lettermark-nc"
    }

    /// How a run sits after the run before it.
    public enum Join: Equatable, Sendable {
        /// The first run, or a new line: its baseline is this far below the first run's baseline (points).
        /// The line is centred on its ink (spec 3.3).
        case line(baselinePoints: Double)
        /// On the same baseline, its ink this far after the previous run's ink (4.2).
        case inkGap(points: Double)
        /// On the same baseline, at the previous run's advance (4.5: "N" then "c").
        case advance
    }

    /// One run of a lockup, in the units of the spec (points of the 1x artwork).
    public struct Run: Equatable, Sendable {
        public var text: String
        public var italic: Bool
        /// 600 (SemiBold) or 700 (Bold).
        public var weight: Int
        /// Letter spacing in em (spec tracking / 1000).
        public var tracking: Double
        public var sizePoints: Double
        public var join: Join
    }

    /// The runs of a lockup, from the spec table.
    /// - Ensures: the runs in reading order; every value is the spec's, unchanged.
    public static func runs(_ lockup: Lockup) -> [Run] {
        switch lockup {
        case .wordmarkStacked:
            [Run(text: "New Covenant", italic: true, weight: 600, tracking: -0.028, sizePoints: 150, join: .line(baselinePoints: 0)),
             Run(text: "Bible Fellowship", italic: false, weight: 700, tracking: -0.018, sizePoints: 132, join: .line(baselinePoints: 175.6))]
        case .wordmarkHorizontal:
            [Run(text: "New Covenant", italic: true, weight: 600, tracking: -0.026, sizePoints: 82.92, join: .line(baselinePoints: 0)),
             // The spec text says 17 pt; the vector artwork has 16 pt between the two inks as the engine measures them, and the artwork wins.
             Run(text: "Bible Fellowship", italic: false, weight: 700, tracking: -0.012, sizePoints: 82.92, join: .inkGap(points: 16.0))]
        case .lettermark:
            [Run(text: "NCBF", italic: false, weight: 600, tracking: -0.05, sizePoints: 200, join: .line(baselinePoints: 0))]
        case .lettermarkStacked:
            [Run(text: "NC", italic: false, weight: 600, tracking: -0.05, sizePoints: 200, join: .line(baselinePoints: 0)),
             Run(text: "BF", italic: false, weight: 600, tracking: -0.05, sizePoints: 200, join: .line(baselinePoints: 168))]
        case .lettermarkNc:
            [Run(text: "N", italic: false, weight: 600, tracking: 0, sizePoints: 200, join: .line(baselinePoints: 0)),
             Run(text: "c", italic: true, weight: 600, tracking: 0, sizePoints: 200, join: .advance)]
        }
    }

    /// Where a lockup goes in a scene.
    public struct Placement: Sendable {
        /// Centre of the lockup's ink box, as a fraction of the canvas (x of width, y of height).
        public var centerX: Double
        public var centerY: Double
        /// Canvas pixels per point of the spec artwork (2 for the @2x pictures). `inkHeightPoints` turns an ink height into this.
        public var pixelsPerPoint: Double
        public var color: String
        public var canvasWidth: Double
        public var canvasHeight: Double
        /// The node id of each run, in run order.
        public var ids: [String]

        public init(centerX: Double, centerY: Double, pixelsPerPoint: Double, color: String, canvasWidth: Double, canvasHeight: Double, ids: [String]) {
            self.centerX = centerX
            self.centerY = centerY
            self.pixelsPerPoint = pixelsPerPoint
            self.color = color
            self.canvasWidth = canvasWidth
            self.canvasHeight = canvasHeight
            self.ids = ids
        }
    }

    /// The `Text` nodes of one lockup.
    /// - Requires: `fonts` is an asset folder whose `Fonts` holds `Fraunces-roman.ttf` and `Fraunces-italic.ttf`;
    ///   `placement.ids` has one id for each run.
    /// - Ensures: one Text per run with `fontFamily` Fraunces, `opticalSize` 144, `soft` 0, `wonk` 1, the run's weight,
    ///   italic and tracking, `anchorX` left and `baseline` true, and sizes and places scaled from the spec so that the
    ///   combined ink box (measured with the export engine) is centred at the placement centre, at
    ///   `placement.pixelsPerPoint` canvas pixels per spec point. Each line is centred on its ink bounds, not on its advance (spec 3.3).
    /// - Throws: when the engine cannot render the measuring scene.
    public static func nodes(_ lockup: Lockup, _ placement: Placement, fonts: URL) throws -> [JSON] {
        let runs = runs(lockup)
        precondition(placement.ids.count == runs.count, "one id for each run")
        let laid = try layout(runs, fonts: fonts)
        // Spec points -> canvas pixels.
        let scale = placement.pixelsPerPoint
        let centerX = placement.centerX * placement.canvasWidth, centerY = placement.centerY * placement.canvasHeight
        let midX = (laid.ink.x0 + laid.ink.x1) / 2, midY = (laid.ink.y0 + laid.ink.y1) / 2
        return zip(runs, zip(laid.pens, placement.ids)).map { run, pair in
            let (pen, id) = pair
            let x = centerX + (pen.x - midX) * scale
            let y = centerY + (pen.y - midY) * scale
            var props: JSONObject = ["text": .string(run.text), "fontFamily": .string("Fraunces"), "fontWeight": .int(run.weight)]
            if run.italic { props["italic"] = .bool(true) }
            props["opticalSize"] = .int(144)
            props["soft"] = .int(0)
            props["wonk"] = .int(1)
            props["letterSpacing"] = .double(run.tracking)
            props["fontSize"] = .double(round6(run.sizePoints * scale / placement.canvasHeight))
            props["lineHeight"] = .int(1)
            props["color"] = .string(placement.color)
            props["anchorX"] = .string("left")
            props["textAlign"] = .string("left")
            props["baseline"] = .bool(true)
            props["center"] = ["x": .double(round6(x / placement.canvasWidth)), "y": .double(round6(y / placement.canvasHeight))]
            return SceneFile.node("Text", id, props)
        }
    }

    /// The height of a lockup's ink in spec points, as the export engine draws it.
    public static func inkHeightPoints(_ lockup: Lockup, fonts: URL) throws -> Double {
        let ink = try layout(runs(lockup), fonts: fonts).ink
        return ink.y1 - ink.y0
    }

    /// The props that `nodes` sets on a logo Text; a migration replaces exactly these.
    public static let ownedProps = ["text", "fontFamily", "fontWeight", "italic", "opticalSize", "soft", "wonk", "letterSpacing",
                                    "fontSize", "lineHeight", "anchorX", "textAlign", "baseline", "center", "width", "origin",
                                    "textTransform", "fontWidth", "rotation"]

    /// The ink box of some Text nodes as the export engine draws them, as fractions of the canvas, or nil when they draw no ink.
    /// - Requires: `fonts` is the scene's asset folder; the nodes have no transformed parents.
    public static func inkBox(of texts: [JSONObject], canvasWidth: Int, canvasHeight: Int, fonts: URL) throws -> (x0: Double, y0: Double, x1: Double, y1: Double)? {
        let children = texts.enumerated().map { index, node -> JSON in
            var props = node["props"]?.object ?? [:]
            props["color"] = .string("#FFFFFF")
            props["opacity"] = .int(1)
            return SceneFile.node("Text", "t\(index)", props)
        }
        let image = try StillRender.render(document(width: canvasWidth, height: canvasHeight, children), assets: fonts)
        guard let box = inkBox(image) else { return nil }
        return (Double(box.x0) / Double(canvasWidth), Double(box.y0) / Double(canvasHeight),
                Double(box.x1 + 1) / Double(canvasWidth), Double(box.y1 + 1) / Double(canvasHeight))
    }

    /// The texts and tracking that the spec allows for a logo run, by text.
    static let allowed: [String: (italic: Bool, weight: Int, tracking: Set<Double>)] = [
        "New Covenant": (true, 600, [-0.028, -0.026]),
        "Bible Fellowship": (false, 700, [-0.018, -0.012]),
        "NCBF": (false, 600, [-0.05]),
        "NC": (false, 600, [-0.05]),
        "BF": (false, 600, [-0.05]),
    ]

    /// The logo issues of one scene: a `Text` whose text is a logo run ("New Covenant", "Bible Fellowship", "NCBF",
    /// "NC", "BF") but whose face props differ from the spec, and any `ImageTexture` of a logo file.
    /// - Ensures: an empty list for a scene that follows I-APP-LOGO-1. Positions are not checked here; the
    ///   render check in `scenelib logo-check` covers the set lockups.
    public static func issues(in root: JSON, sceneID: String) -> [String] {
        allNodes(root).compactMap { node in
            let id = node["id"]?.string ?? "?"
            let props = node["props"]?.object ?? [:]
            switch node["type"]?.string {
            case "ImageTexture":
                let url = props["url"]?.string ?? ""
                let isLogo = url.range(of: #"ncbf-(wordmark|lettermark)|logo"#, options: [.regularExpression, .caseInsensitive]) != nil
                return isLogo ? "\(sceneID)/\(id): the logo is an image (\(url)); use NCBFLogo text" : nil
            case "Text":
                guard let text = props["text"]?.string, let rule = allowed[text] else { return nil }
                let wrong = wrongProps(props, rule)
                return wrong.isEmpty ? nil : "\(sceneID)/\(id): \"\(text)\" differs from the logo spec in \(wrong.joined(separator: ", "))"
            default:
                return nil
            }
        }
    }

    /// The names of the face props of a logo Text that differ from the spec.
    static func wrongProps(_ props: JSONObject, _ rule: (italic: Bool, weight: Int, tracking: Set<Double>)) -> [String] {
        let checks: [(String, Bool)] = [
            ("fontFamily", props["fontFamily"]?.string == "Fraunces"),
            ("fontWeight", props["fontWeight"]?.number == Double(rule.weight)),
            ("italic", (props["italic"] == .bool(true)) == rule.italic),
            ("opticalSize", props["opticalSize"]?.number == 144),
            ("soft", props["soft"]?.number == 0),
            ("wonk", props["wonk"]?.number == 1),
            ("letterSpacing", rule.tracking.contains(props["letterSpacing"]?.number ?? .nan)),
            ("textTransform", (props["textTransform"]?.string ?? "none") == "none"),
            ("fontWidth", (props["fontWidth"]?.number ?? 0) == 0),
        ]
        return checks.filter { !$0.1 }.map(\.0)
    }

    // MARK: Migration

    /// One logo of a scene, set again to the spec.
    public struct Replacement: Sendable {
        public var lockup: Lockup
        /// The new props of each logo node, by node id. A migration also removes the `ownedProps` that are not here.
        public var props: [(id: String, props: JSONObject)]
    }

    /// The asset folder that holds the measuring fonts (`Tools/SceneLibrary/Fixtures/logo`).
    public static func measuringFonts(_ folders: AppFolders) -> URL {
        folders.app.appending(path: "Tools/SceneLibrary/Fixtures/logo")
    }

    /// The logos of a scene, set again to the spec at the same ink centre, ink height and colour.
    /// - Ensures: the logo Texts are grouped by parent: "New Covenant" with "Bible Fellowship" (stacked when their
    ///   `center.y` differ by more than half a font size, else one line), and "NCBF" alone (lettermark).
    ///   Each logo keeps the centre and the height of the ink box that the engine draws today.
    /// - Throws: when a logo has no ink, or a "New Covenant" has no "Bible Fellowship" beside it.
    public static func replacements(in scene: JSONObject, fonts: URL) throws -> [Replacement] {
        let width = Int(scene["canvas"]?["width"]?.number ?? 1920), height = Int(scene["canvas"]?["height"]?.number ?? 1080)
        var byParent: [String: [JSONObject]] = [:]
        var order: [String] = []
        func walk(_ node: JSON) {
            guard let object = node.object else { return }
            for child in object["children"]?.array ?? [] {
                if let c = child.object, c["type"]?.string == "Text", let text = c["props"]?["text"]?.string,
                   ["New Covenant", "Bible Fellowship", "NCBF"].contains(text) {
                    let parent = object["id"]?.string ?? ""
                    if byParent[parent] == nil { order.append(parent) }
                    byParent[parent, default: []].append(c)
                }
                walk(child)
            }
        }
        walk(scene["root"] ?? .null)
        var result: [Replacement] = []
        for parent in order {
            let texts = byParent[parent]!
            var groups: [(Lockup, [JSONObject])] = texts.filter { $0["props"]?["text"]?.string == "NCBF" }.map { (.lettermark, [$0]) }
            let italic = texts.filter { $0["props"]?["text"]?.string == "New Covenant" }
            let roman = texts.filter { $0["props"]?["text"]?.string == "Bible Fellowship" }
            guard italic.count == roman.count else { throw ToolError("\(scene["id"]?.string ?? "?")/\(parent): a wordmark part has no partner") }
            for (i, r) in zip(italic, roman) {
                let yi = i["props"]?["center"]?["y"]?.number ?? 0.5, yr = r["props"]?["center"]?["y"]?.number ?? 0.5
                let size = i["props"]?["fontSize"]?.number ?? 0.07
                groups.append((abs(yi - yr) > size / 2 ? .wordmarkStacked : .wordmarkHorizontal, [i, r]))
            }
            for (lockup, nodes) in groups {
                guard let box = try inkBox(of: nodes, canvasWidth: width, canvasHeight: height, fonts: fonts) else {
                    throw ToolError("\(scene["id"]?.string ?? "?")/\(parent): a logo draws no ink")
                }
                let inkPixels = (box.y1 - box.y0) * Double(height)
                let placement = Placement(centerX: (box.x0 + box.x1) / 2, centerY: (box.y0 + box.y1) / 2,
                                          pixelsPerPoint: inkPixels / (try inkHeightPoints(lockup, fonts: fonts)),
                                          color: nodes[0]["props"]?["color"]?.string ?? "#FFFFFF",
                                          canvasWidth: Double(width), canvasHeight: Double(height),
                                          ids: nodes.map { $0["id"]?.string ?? "" })
                let built = try Self.nodes(lockup, placement, fonts: fonts)
                result.append(Replacement(lockup: lockup, props: built.compactMap { node in
                    guard let id = node["id"]?.string, let props = node["props"]?.object else { return nil }
                    return (id, props)
                }))
            }
        }
        return result
    }

    /// The `lumen scene.edit` operations of some replacements: `setProps` with the new props, then `removeProps`
    /// for the owned props that the node has and the new props do not.
    public static func operations(_ replacements: [Replacement], in scene: JSONObject) -> [JSON] {
        var ops: [JSON] = []
        let root = scene["root"] ?? .null
        for replacement in replacements { for (id, props) in replacement.props {
            let old = SceneFile.node(id: id, in: root)?["props"]?.object ?? [:]
            let stale = ownedProps.filter { old[$0] != nil && props[$0] == nil }
            ops.append(["op": "setProps", "node": .string(id), "props": .object(props)])
            if !stale.isEmpty { ops.append(["op": "removeProps", "node": .string(id), "names": .array(stale.map { .string($0) })]) }
        } }
        return ops
    }

    /// The scene with its logos replaced (for files that `scenelib` writes, such as templates).
    public static func migrated(_ scene: JSONObject, fonts: URL) throws -> JSONObject {
        var root = scene["root"] ?? .null
        for replacement in try replacements(in: scene, fonts: fonts) { for (id, props) in replacement.props {
            root = SceneFile.edit(root, id: id) { node in
                var kept = (node["props"]?.object ?? [:])
                for name in ownedProps { kept[name] = nil }
                node["props"] = .object(kept.merging(props))
            }
        } }
        var result = scene
        result["root"] = root
        return result
    }

    // MARK: Checks

    /// The result of rendering one lockup and comparing it with its Logo Package picture.
    public struct LockupReport: Sendable {
        public var lockup: Lockup
        /// Largest difference of an ink-box edge, in pixels of the 2x picture (2 or less passes: sub-pixel placement).
        public var boxError: Int
        /// Differing pixels that are not next to a reference edge, as a share of the ink.
        public var farShare: Double
        public var passed: Bool { boxError <= 2 && farShare <= farLimit }
    }

    /// The share of the ink that may differ away from the letter edges, at the best shift of up to 1 px. A wrong
    /// weight, optical size, wonk, tracking or spacing gives 1 % or more (measured 2026-12-03).
    public static let farLimit = 0.004

    /// Renders every lockup at the size of its reference picture and compares the two (I-APP-LOGO-1).
    /// - Requires: `fixtures` holds `<lockup>@2x.png` and `Fonts/Fraunces-{roman,italic}.ttf`.
    public static func renderCheck(fixtures: URL) throws -> [LockupReport] {
        try Lockup.allCases.map { lockup in
            let reference = try RGBImage(contentsOf: fixtures.appending(path: "\(lockup.rawValue)@2x.png"))
            guard let refBox = inkBox(reference) else { throw ToolError("no ink in the \(lockup.rawValue) picture") }
            let w = Double(reference.width), h = Double(reference.height)
            // The @2x artwork is 2 px per point, except the square avatars, which the spec scales to fit a circle (4.3, 4.5).
            let square: Set<Lockup> = [.lettermarkStacked, .lettermarkNc]
            let scale = square.contains(lockup) ? Double(refBox.y1 + 1 - refBox.y0) / (try inkHeightPoints(lockup, fonts: fixtures)) : 2
            let placement = Placement(centerX: Double(refBox.x0 + refBox.x1 + 1) / 2 / w, centerY: Double(refBox.y0 + refBox.y1 + 1) / 2 / h,
                                      pixelsPerPoint: scale, color: "#FFFFFF",
                                      canvasWidth: w, canvasHeight: h, ids: runs(lockup).indices.map { "r\($0)" })
            let nodes = try nodes(lockup, placement, fonts: fixtures)
            let keep = ProcessInfo.processInfo.environment["NCBF_LOGO_CHECK_OUT"].map { URL(fileURLWithPath: $0).appending(path: "\(lockup.rawValue).png") }
            let image = try StillRender.render(document(width: reference.width, height: reference.height, nodes), assets: fixtures, keepAt: keep)
            guard let box = inkBox(image) else { throw ToolError("the engine drew no ink for \(lockup.rawValue)") }
            let boxError = [abs(box.x0 - refBox.x0), abs(box.y0 - refBox.y0), abs(box.x1 - refBox.x1), abs(box.y1 - refBox.y1)].max()!
            // The best of the shifts up to 1 px: a sub-pixel offset is not a difference of the letters.
            var best = 1.0
            for dy in -1...1 { for dx in -1...1 {
                var far = 0, ink = 0
                for y in 1..<(reference.height - 1) { for x in 1..<(reference.width - 1) {
                    let a = reference.luma(x, y) > 127, b = image.luma(x + dx, y + dy) > 127
                    if a || b { ink += 1 }
                    if a != b && !isEdge(reference, x, y) { far += 1 }
                } }
                best = min(best, Double(far) / Double(max(ink, 1)))
            } }
            return LockupReport(lockup: lockup, boxError: boxError, farShare: best)
        }
    }

    /// True when the 3 x 3 block around (x, y) of the picture holds both ink and no ink.
    static func isEdge(_ image: RGBImage, _ x: Int, _ y: Int) -> Bool {
        var on = false, off = false
        for yy in max(y - 1, 0)...min(y + 1, image.height - 1) { for xx in max(x - 1, 0)...min(x + 1, image.width - 1) {
            if image.luma(xx, yy) > 127 { on = true } else { off = true }
        } }
        return on && off
    }

    /// The logo issues of every scene file in `Libraries/` (I-APP-LOGO-1).
    public static func libraryIssues(_ folders: AppFolders) throws -> [String] {
        var issues: [String] = []
        for url in folders.libraryFolders().flatMap(sceneFiles(in:)) {
            let scene = try SceneFile.read(url)
            issues += Self.issues(in: scene["root"] ?? .null, sceneID: scene["id"]?.string ?? url.lastPathComponent)
        }
        return issues.sorted()
    }

    // MARK: Layout

    /// The ink of one run in em, with the pen at (0, 0) and y down, and its advance.
    struct Metrics: Sendable {
        var x0: Double, y0: Double, x1: Double, y1: Double, advance: Double
    }

    /// The pens of the runs and the ink box of the whole lockup, in spec points (pen of run 0 at the origin).
    static func layout(_ runs: [Run], fonts: URL) throws -> (pens: [(x: Double, y: Double)], ink: (x0: Double, y0: Double, x1: Double, y1: Double)) {
        var pens: [(x: Double, y: Double)] = []
        var boxes: [(x0: Double, y0: Double, x1: Double, y1: Double)] = []
        for run in runs {
            let m = try metrics(run, fonts: fonts)
            let s = run.sizePoints
            var pen: (x: Double, y: Double)
            switch run.join {
            case .line(let baseline):
                pen = (-(m.x0 + m.x1) / 2 * s, baseline)   // ink centred on x = 0
            case .inkGap(let gap):
                pen = (boxes.last!.x1 + gap - m.x0 * s, pens.last!.y)
            case .advance:
                let previous = runs[pens.count - 1]
                pen = (pens.last!.x + (try metrics(previous, fonts: fonts)).advance * previous.sizePoints, pens.last!.y)
            }
            pens.append(pen)
            boxes.append((pen.x + m.x0 * s, pen.y + m.y0 * s, pen.x + m.x1 * s, pen.y + m.y1 * s))
        }
        // A one-line group of runs (4.2, 4.5) is centred on its ink as a whole.
        if case .line = runs.last!.join {} else {
            let shift = (boxes.map(\.x0).min()! + boxes.map(\.x1).max()!) / 2
            pens = pens.map { ($0.x - shift, $0.y) }
            boxes = boxes.map { ($0.x0 - shift, $0.y0, $0.x1 - shift, $0.y1) }
        }
        let ink = (boxes.map(\.x0).min()!, boxes.map(\.y0).min()!, boxes.map(\.x1).max()!, boxes.map(\.y1).max()!)
        return (pens, ink)
    }

    private static let cache = Mutex<[String: Metrics]>([:])

    /// Measures a run with the export engine at 600 px per em: once with the pen on the left, once on the right.
    static func metrics(_ run: Run, fonts: URL) throws -> Metrics {
        let key = "\(fonts.path)|\(run.text)|\(run.italic)|\(run.weight)|\(run.tracking)"
        if let hit = cache.withLock({ $0[key] }) { return hit }
        let em = 600.0, width = 8000, height = 1800, penX = 4000.0, penY = 1200.0
        func render(_ anchor: String) throws -> (x0: Int, y0: Int, x1: Int, y1: Int) {
            var props: JSONObject = ["text": .string(run.text), "fontFamily": .string("Fraunces"), "fontWeight": .int(run.weight)]
            if run.italic { props["italic"] = .bool(true) }
            props["opticalSize"] = .int(144)
            props["soft"] = .int(0)
            props["wonk"] = .int(1)
            props["letterSpacing"] = .double(run.tracking)
            props["fontSize"] = .double(em / Double(height))
            props["lineHeight"] = .int(1)
            props["color"] = .string("#FFFFFF")
            props["anchorX"] = .string(anchor)
            props["textAlign"] = .string(anchor)
            props["baseline"] = .bool(true)
            props["center"] = ["x": .double(penX / Double(width)), "y": .double(penY / Double(height))]
            let image = try StillRender.render(document(width: width, height: height, [SceneFile.node("Text", "t", props)]), assets: fonts)
            guard let box = inkBox(image) else { throw ToolError("the engine drew no ink for \"\(run.text)\"") }
            return box
        }
        let left = try render("left"), right = try render("right")
        let m = Metrics(x0: (Double(left.x0) - penX) / em, y0: (Double(left.y0) - penY) / em,
                        x1: (Double(left.x1 + 1) - penX) / em, y1: (Double(left.y1 + 1) - penY) / em,
                        advance: Double(left.x0 - right.x0) / em)
        if ProcessInfo.processInfo.environment["NCBF_LOGO_DEBUG"] != nil { print("metrics", run.text, left, right, m) }
        cache.withLock { $0[key] = m }
        return m
    }

    static func document(width: Int, height: Int, _ children: [JSON]) -> JSONObject {
        ["schemaVersion": .int(1),
         "canvas": ["width": .int(width), "height": .int(height), "fps": .int(1), "durationSeconds": .int(0)],
         "id": "ncbf-logo-measure",
         "meta": ["name": "ncbf-logo-measure", "kind": "still", "tags": .array([])],
         "root": SceneFile.node("Group", "root", [:], children: children)]
    }

    /// The box of the pixels brighter than mid grey (white ink on the black of an empty canvas).
    static func inkBox(_ image: RGBImage) -> (x0: Int, y0: Int, x1: Int, y1: Int)? {
        var box = (x0: Int.max, y0: Int.max, x1: -1, y1: -1)
        for y in 0..<image.height { for x in 0..<image.width where image.luma(x, y) > 127 {
            box = (min(box.x0, x), min(box.y0, y), max(box.x1, x), max(box.y1, y))
        } }
        return box.x1 < 0 ? nil : box
    }

    /// Every node of a tree, filters included.
    static func allNodes(_ root: JSON) -> [JSONObject] {
        guard let node = root.object else { return [] }
        return [node] + ((node["children"]?.array ?? []) + (node["filters"]?.array ?? [])).flatMap(allNodes)
    }

    static func round6(_ value: Double) -> Double { (value * 1_000_000).rounded() / 1_000_000 }
}
