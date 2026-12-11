import XCTest
@testable import ImmichDesktop

final class TagTests: XCTestCase {
    func testTreeNestsByPathAndSortsNaturally() {
        let tags = [tag("People/Ila"), tag("Trips"), tag("People"), tag("People/Abe"),
                    tag("Trips/Utah/Zion"), tag("Trips/Utah"), tag("item 10"), tag("item 9")]
        let tree = TagNode.tree(tags)

        XCTAssertEqual(tree.map(\.tag.value), ["item 9", "item 10", "People", "Trips"])
        XCTAssertEqual(tree[2].children?.map(\.tag.value), ["People/Abe", "People/Ila"])
        XCTAssertNil(tree[2].children?[0].children)
        XCTAssertEqual(tree[3].children?.first?.children?.map(\.tag.value), ["Trips/Utah/Zion"])
        XCTAssertNil(tree[0].children)
    }

    func testTagWhoseParentIsMissingStaysAtTheTop() {
        let tree = TagNode.tree([tag("Old/Child"), tag("Old/Child/Leaf")])
        XCTAssertEqual(tree.map(\.tag.value), ["Old/Child"])
        XCTAssertEqual(tree[0].children?.map(\.tag.value), ["Old/Child/Leaf"])
    }

    func testDuplicateValuesAppearOnce() {
        XCTAssertEqual(TagNode.tree([tag("A", id: "1"), tag("A", id: "2")]).count, 1)
    }

    func testNormalizedPath() {
        XCTAssertEqual(TagNode.normalizedPath(" Trips / Utah/ "), "Trips/Utah")
        XCTAssertEqual(TagNode.normalizedPath("//a//b"), "a/b")
        XCTAssertEqual(TagNode.normalizedPath(" / "), "")
        XCTAssertNil(TagNode.parentValue(of: "Trips"))
        XCTAssertEqual(TagNode.parentValue(of: "Trips/Utah/Zion"), "Trips/Utah")
    }

    @MainActor func testRemovingATagDropsAssetsOnlyFromThatTagsList() {
        typealias Model = GalleryViewModel
        XCTAssertTrue(Model.removes(.removeTag(id: "t"), from: .tag(id: "t")))
        XCTAssertFalse(Model.removes(.removeTag(id: "t"), from: .tag(id: "other")))
        XCTAssertFalse(Model.removes(.removeTag(id: "t"), from: .timeline))
        XCTAssertTrue(Model.removes(.archive(true), from: .tag(id: "t")))
    }

    func testDecodesServerTagAndAssetTags() throws {
        let json = """
            {"id":"a","type":"IMAGE","originalFileName":"x.jpg","tags":[
             {"id":"t1","name":"Ila","value":"People/Ila","parentId":"p","createdAt":"2026-09-24T08:00:05.278Z",
              "updatedAt":"2026-09-24T08:00:05.278Z"}]}
            """
        let asset = try JSONDecoder().decode(ImmichAsset.self, from: Data(json.utf8))
        XCTAssertEqual(asset.tags, [ImmichTag(id: "t1", name: "Ila", value: "People/Ila", parentId: "p")])
    }

    private func tag(_ value: String, id: String? = nil) -> ImmichTag {
        ImmichTag(id: id ?? value, name: String(value.split(separator: "/").last ?? ""), value: value)
    }
}
