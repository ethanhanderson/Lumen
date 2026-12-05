import Foundation
import LumenComponents
import LumenEdit
import Testing

struct IssueCase: Sendable, CustomTestStringConvertible {
    let name: String
    let document: SceneDocument
    let code: SceneIssue.Code
    var testDescription: String { name }
}

/// Changes the fixture with one edit to its tree.
private func mutated(_ change: (inout SceneDocument) -> Void) -> SceneDocument {
    var document = Fixture.document()
    change(&document)
    return document
}

let issueCases: [IssueCase] = [
    IssueCase(name: "invalidSceneID", document: mutated { $0.id = "Bad ID" }, code: .invalidSceneID),
    IssueCase(name: "missingMetaKind", document: mutated { $0.meta = SceneMeta(name: "No kind") }, code: .missingMetaKind),
    IssueCase(name: "unknownType", document: mutated { $0.root.children.append(SceneNode(type: "Bogus", id: "x")) }, code: .unknownType),
    IssueCase(name: "unknownProp", document: mutated { $0.root.children[1].props["bogus"] = .number(1) }, code: .unknownProp),
    IssueCase(name: "wrongPropType", document: mutated { $0.root.children[1].props["size"] = .string("big") }, code: .wrongPropType),
    IssueCase(name: "missingNodeID", document: mutated { $0.root.children.append(SceneNode(type: "Group")) }, code: .missingNodeID),
    IssueCase(name: "invalidNodeID", document: mutated { $0.root.children.append(SceneNode(type: "Group", id: "a.b")) }, code: .invalidNodeID),
    IssueCase(name: "duplicateNodeID", document: mutated { $0.root.children.append(SceneNode(type: "Group", id: "bg")) }, code: .duplicateNodeID),
    IssueCase(name: "unresolvedTarget", document: mutated { $0.timeline?.tracks.append(TimelineTrack(target: "ghost.opacity", keys: [TimelineKey(t: 0, v: 0)])) }, code: .unresolvedTarget),
    IssueCase(name: "duplicateTarget", document: mutated { $0.timeline?.tracks.append(TimelineTrack(target: "title.opacity", keys: [TimelineKey(t: 0, v: 0)])) }, code: .duplicateTarget),
    IssueCase(name: "nonFiniteNumber", document: mutated { $0.root.children[1].props["size"] = .number(.nan) }, code: .nonFiniteNumber),
    IssueCase(name: "nonFiniteNumber in a track key", document: mutated { $0.timeline?.tracks[0].keys = [TimelineKey(t: 0, v: .infinity)] }, code: .nonFiniteNumber),
    IssueCase(name: "unsortedKeys", document: mutated { $0.timeline?.tracks[0].keys = [TimelineKey(t: 1, v: 1), TimelineKey(t: 0, v: 0)] }, code: .unsortedKeys),
    IssueCase(name: "unknownHideID", document: mutated { $0.export.still?.hide = ["ghost"] }, code: .unknownHideID),
    IssueCase(name: "invalidAssetFolder", document: mutated { $0.assets.folder = "Bad Folder" }, code: .invalidAssetFolder)
]

@Suite("SceneValidator")
struct SceneValidatorTests {
    /// The codes that only `SceneEditor` reports (`SceneValidator` never does).
    private static let editorOnly: Set<SceneIssue.Code> = [.unknownNode, .invalidIndex, .invalidMove]

    @Test("each code that the validator can report has a case in the table")
    func tableCoversEveryCode() {
        #expect(Set(issueCases.map(\.code)) == Set(SceneIssue.Code.allCases).subtracting(Self.editorOnly))
    }

    @Test("a duplicated id is reported once per extra use")
    func duplicateIDIsReportedOncePerExtraUse() {
        var document = Fixture.document()
        document.root.children.append(SceneNode(type: "Group", id: "bg"))
        document.root.children.append(SceneNode(type: "Group", id: "bg"))
        let codes = SceneValidator.issues(in: document, catalog: Fixture.catalog).map(\.code)
        #expect(codes == [.duplicateNodeID, .duplicateNodeID])
    }

    @Test("a prop with two value kinds accepts either and rejects the rest")
    func propWithTwoTypesAcceptsEither() {
        let catalog = ComponentCatalog(common: [], components: [
            ComponentSpec(name: "Group", props: []),
            ComponentSpec(name: "Text", props: [PropSpec(name: "anchorX", types: [.number, .string])])
        ])
        func issues(_ value: JSONValue) -> [SceneIssue.Code] {
            let document = SceneDocument(
                id: "two-types", meta: SceneMeta(name: "T", kind: .still), canvas: CanvasSettings(width: 10, height: 10),
                root: SceneNode(type: "Group", id: "root", children: [SceneNode(type: "Text", id: "t", props: ["anchorX": value])])
            )
            return SceneValidator.issues(in: document, catalog: catalog).map(\.code)
        }
        #expect(issues(.number(0.5)).isEmpty)
        #expect(issues(.string("left")).isEmpty)
        #expect(issues(.bool(true)) == [.wrongPropType])
    }

    @Test("I-APP-SCN-6: a document that breaks one rule gives that code", arguments: issueCases)
    func brokenRuleGivesItsCode(_ item: IssueCase) {
        let issues = SceneValidator.issues(in: item.document, catalog: Fixture.catalog)
        #expect(issues.map(\.code) == [item.code])
    }

    @Test func validFixtureHasNoIssue() {
        #expect(SceneValidator.issues(in: Fixture.document(), catalog: Fixture.catalog).isEmpty)
    }

    @Test func reportsAllIssuesNotTheFirst() {
        var document = Fixture.document()
        document.id = "Bad ID"
        document.root.children[1].props["bogus"] = .number(1)
        document.export.still?.hide = ["ghost"]
        let codes = Set(SceneValidator.issues(in: document, catalog: Fixture.catalog).map(\.code))
        #expect(codes == [.invalidSceneID, .unknownProp, .unknownHideID])
    }

    @Test("I-APP-SCN-6: a shipped library scene has no issue", arguments: realSceneURLs)
    func shippedSceneIsValid(_ url: URL) throws {
        guard let catalog = shippedCatalog() else { return }
        let document = try SceneStore.load(from: url)
        #expect(SceneValidator.issues(in: document, catalog: catalog).isEmpty)
    }

    // MARK: Digest and canonical form

    @Test func equalDocumentsHaveEqualDigests() {
        #expect(SceneDigest.of(Fixture.document()) == SceneDigest.of(Fixture.document()))
    }

    @Test func changedPropChangesDigest() {
        var document = Fixture.document()
        document.root.children[1].props["size"] = .number(33)
        #expect(SceneDigest.of(document) != SceneDigest.of(Fixture.document()))
    }

    @Test func digestIsSixteenLowercaseHexCharacters() {
        let value = SceneDigest.of(Fixture.document()).value
        #expect(value.count == 16)
        #expect(value.allSatisfy { "0123456789abcdef".contains($0) })
    }

    @Test func canonicalFormRoundTrips() throws {
        let document = Fixture.document()
        #expect(try SceneCanonical.decode(SceneCanonical.data(document)) == document)
    }

    @Test("a shipped scene round-trips through the canonical form", arguments: realSceneURLs)
    func shippedSceneRoundTrips(_ url: URL) throws {
        let document = try SceneStore.load(from: url)
        #expect(try SceneCanonical.decode(SceneCanonical.data(document)) == document)
    }
}
