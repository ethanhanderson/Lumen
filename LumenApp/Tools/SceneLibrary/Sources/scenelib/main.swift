import Foundation
import SceneLibraryKit

// scenelib: writes and checks the generated parts of the scene libraries (Lumen `INVARIANTS.md` I-APP-SCN-5).
// Exit codes: 0 done or up to date, 1 out of date or a check failed, 2 usage or a read error.

let usage = """
usage: swift run --package-path Tools/SceneLibrary scenelib <command> [--check] [--app <folder>] [--engine <folder>]

  examples          the Examples library (Libraries/examples/examples) from Lumen/Scenes/Examples/*.lumen.json
  lower-thirds      the four lower thirds in the Live Overlays category of the library ncbf-live, with their asset folders
  fixtures          the engine test fixtures (LumenEngine/Tests/LumenEngineTests/Fixtures) from the NCBF libraries
  check             --check of examples, lower-thirds and fixtures, and the logo props of every library scene (I-APP-LOGO-1)
  logo-check        render each NCBF logo lockup and compare it with Fixtures/logo (I-APP-LOGO-1)
  logo-ops FILE...  print the lumen scene.edit operations that set the logos of library scene files to the spec
  logo-migrate FILE...  set the logos of scenelib-owned scene files to the spec, in place
  format <file>...  rewrites hand-edited library JSON files in the library byte format (the round-trip test)

  --check   compares with the files on disk, prints "up to date" or "out of date", and writes nothing.

  The Libraries folder is Libraries in the app folder. Set LUMEN_LIBRARIES_ROOT to use another one (a copy).
"""

var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func option(_ name: String) -> URL? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
    return URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
}
let folders = AppFolders.located(app: option("--app"), engine: option("--engine"))
let checkOnly = arguments.contains("--check")
arguments.removeAll { $0 == "--check" }
guard let command = arguments.first else {
    print(usage)
    exit(2)
}

@MainActor func relative(_ url: URL) -> String {
    let base = folders.app.deletingLastPathComponent().path + "/"
    return url.path.hasPrefix(base) ? String(url.path.dropFirst(base.count)) : url.path
}

/// Runs one generator. Returns false when `--check` finds it out of date.
@MainActor func generate(_ name: String, _ plan: () throws -> FilePlan) throws -> Bool {
    let plan = try plan()
    if checkOnly {
        let pending = plan.pending()
        print("\(name): \(pending.isEmpty ? "up to date" : "out of date")")
        for url in pending { print("   - \(relative(url))") }
        return pending.isEmpty
    }
    let changed = try plan.apply()
    print("\(name): " + (changed.isEmpty ? "up to date" : "changed \(changed.count) files"))
    for url in changed { print("   - \(relative(url))") }
    return true
}

@MainActor func fixtures() throws -> Bool {
    if checkOnly {
        let differences = try Fixtures.differences(folders)
        print("fixtures: \(differences.isEmpty ? "up to date" : "out of date")")
        for name in differences { print("   - \(name)") }
        return differences.isEmpty
    }
    let size = try Fixtures.write(folders)
    print("fixtures: wrote \(relative(Fixtures.folder(folders))) (\(size / 1024) KB)")
    return true
}

/// `check`: every generator with `--check`, the logo props of every library scene, and the fixtures.
@MainActor func checkAll() throws -> Bool {
    var all = true
    for (name, plan) in [("examples", ExamplesLibrary.plan), ("lower-thirds", LowerThirds.plan)] as [(String, (AppFolders) throws -> FilePlan)] {
        let pending = try plan(folders).pending()
        print("\(name): \(pending.isEmpty ? "up to date" : "out of date")")
        for url in pending { print("   - \(relative(url))") }
        all = all && pending.isEmpty
    }
    let logoIssues = try NCBFLogo.libraryIssues(folders)
    print("logo (I-APP-LOGO-1): \(logoIssues.isEmpty ? "every logo follows the spec" : "\(logoIssues.count) issues")")
    for issue in logoIssues.prefix(20) { print("   - \(issue)") }
    let differences = try Fixtures.differences(folders)
    print("fixtures: \(differences.isEmpty ? "up to date" : "out of date")")
    for name in differences { print("   - \(name)") }
    return all && logoIssues.isEmpty && differences.isEmpty
}

@MainActor func logoCheck() throws -> Bool {
    let fixtures = folders.app.appending(path: "Tools/SceneLibrary/Fixtures/logo")
    var all = true
    for report in try NCBFLogo.renderCheck(fixtures: fixtures) {
        print("\(report.lockup.rawValue): \(report.passed ? "ok" : "FAILED") (ink box off by \(report.boxError) px, \(String(format: "%.3f", report.farShare * 100)) % of the ink differs away from the edges)")
        all = all && report.passed
    }
    return all
}

/// One JSON line per scene file: the lumen scene.edit operations that set its logos to the spec (I-APP-LOGO-1).
@MainActor func logoOps() throws {
    let fonts = NCBFLogo.measuringFonts(folders)
    for path in arguments.dropFirst() {
        let url = URL(fileURLWithPath: path)
        let scene = try SceneFile.read(url)
        let ops = NCBFLogo.operations(try NCBFLogo.replacements(in: scene, fonts: fonts), in: scene)
        let line: JSON = ["ref": .string("\(AppFolders.libraryID(ofScene: url))/\(scene["id"]?.string ?? "?")"), "ops": .array(ops)]
        print(JSONText.encode(line))
        fflush(stdout)
    }
}

/// Sets the logos of scene files that scenelib owns, in place.
@MainActor func logoMigrate() throws {
    let fonts = NCBFLogo.measuringFonts(folders)
    for path in arguments.dropFirst() {
        let url = URL(fileURLWithPath: path)
        let scene = try NCBFLogo.migrated(try SceneFile.read(url), fonts: fonts)
        try JSONText.file(.object(scene)).write(to: url, atomically: true, encoding: .utf8)
        print("logo-migrate: \(relative(url))")
    }
}

/// Rewrites hand-edited library JSON files in the library byte format (I-APP-SCN-5 round trip).
@MainActor func format() throws {
    var changed = 0
    for path in arguments.dropFirst() {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let data = try Data(contentsOf: url)
        let text = JSONText.file(try JSONText.parse(data))
        if text != String(decoding: data, as: UTF8.self) {
            try Data(text.utf8).write(to: url, options: .atomic)
            changed += 1
            print("format: \(relative(url))")
        }
    }
    print("format: \(changed) changed")
}

do {
    let ok: Bool
    switch command {
    case "examples": ok = try generate("examples") { try ExamplesLibrary.plan(folders) }
    case "lower-thirds": ok = try generate("lower-thirds") { try LowerThirds.plan(folders) }
    case "fixtures": ok = try fixtures()
    case "check": ok = try checkAll()
    case "logo-check": ok = try logoCheck()
    case "logo-ops": try logoOps(); ok = true
    case "logo-migrate": try logoMigrate(); ok = true
    case "format": try format(); ok = true
    default:
        print(usage)
        exit(2)
    }
    exit(ok ? 0 : 1)
} catch {
    FileHandle.standardError.write(Data("scenelib: \(error)\n".utf8))
    exit(2)
}
