import Foundation
import LumenComponents
import LumenEdit
import LumenStore

extension ControlFailure {
    /// The failure that an error of the store, the editor, the canvas or the renderer becomes (the table on
    /// `LocalSceneService.run`).
    static func describing(_ error: any Error) -> ControlFailure {
        switch error {
        case let failure as ControlFailure: return failure
        case let error as StoreError: return from(store: error)
        case let error as EditError: return from(edit: error)
        case is CancellationError:
            return ControlFailure(code: .unavailable, message: "cancelled", fix: "The request was cancelled before it ended. Read the scene again if it was an edit, then run the command again.")
        default:
            // The text of an unknown error can hold paths or other private data, so only its type is named.
            return ControlFailure(code: .internalError, message: "Unexpected error of type \(type(of: error)).", fix: "Run the command again. If it fails again, report this message.")
        }
    }

    private static let readAgain = "Read the scene again with scene.get, check your change against it, then send the edit with the new digest."

    private static func from(store error: StoreError) -> ControlFailure {
        switch error {
        case .notFound, .unknownLibrary, .unknownCategory, .unknownRevision:
            return notFound(error)
        case .duplicate(let ref):
            return ControlFailure(code: .invalid, message: "The scene \(ref) exists already.", fix: "Use another scene id; scene.find lists the ids in use.")
        case .conflict(let expected, let actual):
            return ControlFailure(code: .conflict, message: "The scene changed: you sent digest \(expected), it has digest \(actual).", fix: readAgain, actualDigest: actual)
        case .invalid(let issues):
            return ControlFailure(code: .invalid, message: "The scene breaks the scene format (\(issues.count) issue(s)).", fix: "Fix each issue and send the change again.", issues: issues)
        case .locked, .readOnly:
            return ControlFailure(code: .locked, message: "The scene store is in use by another process or is read-only.", fix: "Open Lumen, or stop the other process that holds the store, then run the command again.")
        case .closed:
            return ControlFailure(code: .unavailable, message: "The scene store is closed.", fix: "Run the command again.")
        case .badQuery(let text):
            return ControlFailure(code: .badRequest, message: "The query is out of range: \(text)", fix: "Change the field that the message names to a value inside the range that it states, then run the command again.")
        case .io(let text):
            return ControlFailure(code: .internalError, message: "The store could not read or write: \(text)", fix: "Check the disk and the store folder, then run the command again.")
        case .unknownFolder, .invalidID, .folderInUse, .libraryExists, .libraryNotEmpty, .pageExists, .linkedCopy, .badLink:
            return from(organize: error)
        }
    }

    /// The errors of linked copies (I-APP-LINK-1). Each one changed nothing.
    private static func from(link error: StoreError) -> ControlFailure {
        switch error {
        case .linkedCopy(let ref, let source):
            return ControlFailure(code: .invalid, message: "The scene \(ref) is a linked copy of \(source), so it takes no edit of its own.", fix: "Edit \(source): the copy follows it. Or unlink the copy first with scene.organize --action unlink --ref \(ref).")
        case .badLink(let text):
            return ControlFailure(code: .invalid, message: "The link cannot be made: \(text)", fix: "Link to a scene that is not itself a linked copy (scene.get shows `link`), with a new scene id.")
        default:
            return ControlFailure(code: .internalError, message: "Unexpected store error \(error).", fix: "Run the command again.")
        }
    }

    /// The errors of folders, new libraries and whole-page writes. Each one changed nothing.
    private static func from(organize error: StoreError) -> ControlFailure {
        switch error {
        case .unknownFolder(let id):
            return ControlFailure(code: .notFound, message: "No folder \"\(id)\".", fix: "List the folders with library.status, or create one with folder.set.")
        case .invalidID(let id):
            return ControlFailure(code: .invalid, message: "\"\(id)\" is not a valid id.", fix: "Use lowercase letters, digits and `-`, starting with a letter or a digit.")
        case .folderInUse(let folder, let libraries):
            return ControlFailure(code: .invalid, message: "The folder \"\(folder)\" still holds the libraries \(libraries.joined(separator: ", ")).", fix: "Move each library out of the folder with library.organize --action setFolder, then delete the folder.")
        case .libraryExists(let id):
            return ControlFailure(code: .invalid, message: "The library \"\(id)\" exists already.", fix: "Use another library id; library.status lists the ids in use.")
        case .libraryNotEmpty(let library, let categories):
            return ControlFailure(code: .invalid, message: "The library \"\(library)\" still has \(categories) page(s).", fix: "Move its pages to another library with library.organize --action movePage, or remove them with --action deletePage, then delete the library.")
        case .pageExists(let key):
            return ControlFailure(code: .invalid, message: "The page \"\(key)\" exists already, so the page cannot move there.", fix: "Move the other page away, or delete it, then move this page again. Nothing changed.")
        default:
            return from(link: error)
        }
    }

    private static func notFound(_ error: StoreError) -> ControlFailure {
        switch error {
        case .notFound(let ref):
            return ControlFailure(code: .notFound, message: "No scene \(ref).", fix: "List scenes with scene.find to get a valid ref.")
        case .unknownLibrary(let id):
            return ControlFailure(code: .notFound, message: "No library \"\(id)\".", fix: "List the libraries with library.status, or scenes with scene.find.")
        case .unknownCategory(let id):
            return ControlFailure(code: .notFound, message: "No category \"\(id)\".", fix: "Find valid categories with scene.find.")
        case .unknownRevision(let ref, let revision):
            return ControlFailure(code: .notFound, message: "The scene \(ref) has no revision \(revision).", fix: "List its revisions with scene.history.")
        default:
            return ControlFailure(code: .internalError, message: "Unexpected error.", fix: "Run the command again.")
        }
    }

    private static func from(edit error: EditError) -> ControlFailure {
        switch error {
        case .conflict(let expected, let actual):
            return ControlFailure(code: .conflict, message: "The scene changed: you sent digest \(expected), it has digest \(actual).", fix: readAgain, actualDigest: actual)
        case .tooManyOps(let count, let limit):
            return ControlFailure(code: .badRequest, message: "The edit has \(count) operations; the limit is \(limit).", fix: "Split the batch into edits of at most \(limit) operations.")
        case .operation(let index, let issue):
            return ControlFailure(code: .invalid, message: "Operation \(index) cannot apply: \(issue.message)", fix: issue.fix, issues: [issue])
        case .invalid(let issues):
            return ControlFailure(code: .invalid, message: "The edit gives a scene that breaks the scene format (\(issues.count) issue(s)).", fix: "Fix each issue and send the edit again.", issues: issues)
        }
    }
}
