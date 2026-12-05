import Foundation
import LumenComponents
import LumenEdit
import Testing

@Suite("SceneOutliner")
struct SceneOutlinerTests {
    private func outline(detail: OutlineDetail = .concise, under: String? = nil, depth: Int? = nil, limit: Int = 2000) -> SceneOutline {
        SceneOutliner.outline(of: Fixture.document(), catalog: Fixture.catalog, detail: detail, under: under, depth: depth, limit: limit)
    }

    @Test func nodesComeInDrawOrder() {
        let result = outline()
        #expect(result.nodes.map(\.id) == Fixture.drawOrder)
        #expect(result.nodes.first?.slot == .root)
        #expect(result.nodes.first { $0.id == "blur" }?.slot == .filter)
        #expect(result.nodes.first { $0.id == "blur" }?.parent == "title")
        #expect(result.nodes.first { $0.id == "label" }?.slot == .child)
        #expect(!result.truncated)
    }

    @Test func limitCutsAndKeepsWholeSceneFacts() {
        let result = outline(limit: 3)
        #expect(result.nodes.map(\.id) == ["root", "bg", "title"])
        #expect(result.truncated)
        #expect(result.nodeCount == Fixture.drawOrder.count)
        #expect(result.digest == SceneDigest.of(Fixture.document()))
    }

    @Test func limitAndDepthAreClampedNotTrapped() {
        #expect(outline(limit: -5).nodes.map(\.id) == ["root"])
        #expect(outline(limit: 0).nodes.map(\.id) == ["root"])
        #expect(outline(limit: 1_000_000).nodes.count == Fixture.drawOrder.count)
        #expect(outline(depth: -3).nodes.map(\.id) == ["root"])
        #expect(outline(depth: -3).truncated)
    }

    @Test func underStartsAtThatNode() {
        let result = outline(under: "card")
        #expect(result.nodes.map(\.id) == ["card", "label", "sub"])
        #expect(result.nodeCount == Fixture.drawOrder.count)
        #expect(outline(under: "ghost").nodes.isEmpty)
    }

    @Test func truncatedCountsOnlyNodesInsideTheRequestedSubtree() {
        // The subtree of `card` has 3 nodes; the 4 nodes outside it are not "left out".
        #expect(!outline(under: "card", limit: 3).truncated)
        #expect(outline(under: "card", limit: 2).truncated)
        #expect(outline(under: "card", depth: 0).truncated)
        #expect(!outline(under: "ghost").truncated)
    }

    @Test func detailedListsOnlyPropsThatDifferFromTheDefault() {
        let detailed = outline(detail: .detailed)
        // title: size 32 is the default, text "Hello" is not.
        #expect(detailed.nodes.first { $0.id == "title" }?.props == ["text": .string("Hello")])
        #expect(detailed.nodes.first { $0.id == "bg" }?.props == ["color": .string("#112233")])
        #expect(outline(detail: .concise).nodes.allSatisfy { $0.props == nil })
    }

    @Test func animatedListsTrackProps() {
        let result = outline()
        #expect(result.nodes.first { $0.id == "title" }?.animated == ["opacity"])
        #expect(result.nodes.first { $0.id == "card" }?.animated == ["transform.offsetX"])
        #expect(result.nodes.first { $0.id == "bg" }?.animated == [])
    }

    @Test func nodeDetailHasOnePropForEachCatalogAndCommonProp() {
        let detail = SceneOutliner.node("title", in: Fixture.document(), catalog: Fixture.catalog)
        #expect(detail?.props.map(\.spec.name).sorted() == ["opacity", "size", "text", "transform"])
        #expect(detail?.props.first { $0.spec.name == "text" }?.isSet == true)
        #expect(detail?.props.first { $0.spec.name == "text" }?.value == .string("Hello"))
        #expect(detail?.props.first { $0.spec.name == "opacity" }?.isSet == false)
        #expect(detail?.props.first { $0.spec.name == "opacity" }?.isAnimated == true)
        #expect(detail?.filters == ["blur"])
        #expect(detail?.tracks.map(\.target) == ["title.opacity"])
        let card = SceneOutliner.node("card", in: Fixture.document(), catalog: Fixture.catalog)
        #expect(card?.children == ["label", "sub"])
    }

    @Test func nodeDetailIsNilForUnknownID() {
        #expect(SceneOutliner.node("ghost", in: Fixture.document(), catalog: Fixture.catalog) == nil)
    }
}
