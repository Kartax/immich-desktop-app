import XCTest
@testable import ImmichDesktop

final class SpotlightTextTests: XCTestCase {
    private func asset(people: [String] = [], city: String? = nil, country: String? = nil,
                       taken: String? = "2024-08-30T21:21:52.334+00:00", caption: String? = nil,
                       type: String = "IMAGE") -> ImmichAsset {
        var exif = ImmichExif(fileSizeInByte: 1, city: city, state: nil, country: country)
        exif.dateTimeOriginal = taken
        exif.description = caption
        var asset = ImmichAsset(id: "x", type: type, originalFileName: "PXL_1.jpg", fileCreatedAt: nil,
                                fileModifiedAt: nil, exifInfo: exif)
        asset.people = people.map { ImmichPerson(id: $0, name: $0, numberOfAssets: nil, isHidden: nil) }
        return asset
    }

    func testTitleIsPeopleAndCity() {
        let text = SpotlightIndexer.text(for: asset(people: ["Riggy", "Nellie"], city: "Salem", country: "United States"))
        XCTAssertEqual(text.title, "Riggy, Nellie · Salem")
        XCTAssertTrue(text.keywords.contains("Riggy"))
        XCTAssertTrue(text.keywords.contains("Salem"))
        XCTAssertTrue(text.keywords.contains("2024"))
        XCTAssertTrue(text.keywords.contains("August"))
        XCTAssertTrue(text.description.contains("Salem, United States"))
        XCTAssertNotNil(text.date)
    }

    func testCaptionWinsAndManyPeopleAreShortened() {
        XCTAssertEqual(SpotlightIndexer.text(for: asset(people: ["A"], caption: "Lake day")).title, "Lake day")
        XCTAssertEqual(SpotlightIndexer.text(for: asset(people: ["A", "B", "C", "D", "E"])).title, "A, B, C +2")
    }

    func testFileNameWhenNothingElseAndVideoKeyword() {
        let text = SpotlightIndexer.text(for: asset(taken: nil, type: "VIDEO"))
        XCTAssertEqual(text.title, "PXL_1.jpg")
        XCTAssertTrue(text.keywords.contains("video"))
        XCTAssertNil(text.date)
    }

    func testParsesDatesWithAndWithoutFractions() {
        XCTAssertNotNil(SpotlightIndexer.parseDate("2024-08-30T21:21:52.334+00:00"))
        XCTAssertNotNil(SpotlightIndexer.parseDate("2024-08-30T21:21:52Z"))
        XCTAssertNil(SpotlightIndexer.parseDate("yesterday"))
    }
}
