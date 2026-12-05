import Foundation
import LumenComponents
import LumenControl
import LumenStore

/// `lumen doctor`: a checklist of what `lumen` needs, as one JSON document. Each check has `ok` and a `fix`.
enum Doctor {
    struct Check: Codable, Equatable {
        var check: String
        var ok: Bool
        var detail: String
        var fix: String
    }

    struct Report: Codable, Equatable {
        var ok: Bool
        var checks: [Check]
    }

    /// Prints the report on stdout.
    /// - Ensures: exit code 0 when every check is ok, else 5.
    static func run(environment: [String: String]) async -> Int32 {
        let report = await report(environment: environment)
        Output.stdout(Output.json(report))
        return report.ok ? 0 : 5
    }

    static func report(environment: [String: String]) async -> Report {
        let location = ServiceConnector.location(environment)
        var checks = [pathCheck(location), socketLengthCheck(location)]
        let remote = await ServiceConnector.remoteService(at: location)
        checks.append(appCheck(location, answers: remote != nil))
        checks.append(contentsOf: await storeChecks(location, environment: environment, appAnswers: remote != nil))
        return Report(ok: checks.allSatisfy(\.ok), checks: checks)
    }

    private static func pathCheck(_ location: StoreLocation) -> Check {
        Check(check: "store path", ok: true, detail: location.directory.path, fix: "")
    }

    private static func socketLengthCheck(_ location: StoreLocation) -> Check {
        let count = location.socketURL.path.utf8.count
        let ok = location.socketPathIsUsable
        return Check(check: "socket path", ok: ok, detail: "\(location.socketURL.path) (\(count) bytes; the limit is 103)",
                     fix: ok ? "" : "Set LUMEN_STORE to a shorter folder path, so that the socket path has fewer than 104 bytes.")
    }

    private static func appCheck(_ location: StoreLocation, answers: Bool) -> Check {
        let exists = FileManager.default.fileExists(atPath: location.socketURL.path)
        let detail = answers ? "The Lumen app answers on the socket; edits show live." : (exists ? "A socket file exists but nothing answers; lumen works on the store directly." : "The Lumen app is not running; lumen works on the store directly.")
        return Check(check: "app", ok: true, detail: detail, fix: "")
    }

    /// The store, the catalog and the scene count. With the app running the app owns the store, so the count comes through it.
    private static func storeChecks(_ location: StoreLocation, environment: [String: String], appAnswers: Bool) async -> [Check] {
        var checks: [Check] = []
        let catalog: ComponentCatalog
        do {
            catalog = try ServiceConnector.shippedCatalog()
            checks.append(Check(check: "catalog", ok: true, detail: "\(catalog.components.count) components, format version \(catalog.formatVersion)", fix: ""))
        } catch {
            return [Check(check: "catalog", ok: false, detail: error.message, fix: error.fix)]
        }
        let response = await ServiceConnector.run(.status, environment: environment)
        guard case .status(let status) = response else {
            if case .failure(let failure) = response {
                checks.append(Check(check: "store", ok: false, detail: failure.message, fix: failure.fix))
            }
            return checks
        }
        checks.append(Check(check: "store", ok: true, detail: appAnswers ? "opened by the Lumen app" : "opened as the writer, then closed", fix: ""))
        checks.append(sceneCheck(status.sceneCount, location: location))
        return checks
    }

    private static func sceneCheck(_ count: Int, location: StoreLocation) -> Check {
        guard count == 0 else { return Check(check: "scenes", ok: true, detail: "\(count) scenes", fix: "") }
        let folder = location.seedLibrariesDirectory?.path ?? "<library folder>"
        return Check(check: "scenes", ok: false, detail: "The store has no scenes.", fix: "Run: lumen library.import --path \(folder)")
    }
}
