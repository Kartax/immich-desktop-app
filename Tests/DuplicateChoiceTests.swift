import XCTest
@testable import ImmichDesktop

final class DuplicateChoiceTests: XCTestCase {
    private func asset(_ id: String, bytes: Int, favorite: Bool = false) -> ImmichAsset {
        var asset = ImmichAsset(id: id, type: "IMAGE", originalFileName: "\(id).jpg", fileCreatedAt: nil,
                                fileModifiedAt: nil,
                                exifInfo: ImmichExif(fileSizeInByte: bytes, city: nil, state: nil, country: nil))
        asset.isFavorite = favorite
        return asset
    }

    func testServerSuggestionWins() {
        let group = ImmichDuplicateGroup(duplicateId: "g", assets: [asset("a", bytes: 10), asset("b", bytes: 99)],
                                         suggestedKeepAssetIds: ["a"])
        XCTAssertEqual(DuplicateChoice.defaultKeep(group), ["a"])
    }

    func testLargestFileWithoutSuggestion() {
        let group = ImmichDuplicateGroup(duplicateId: "g", assets: [asset("a", bytes: 10), asset("b", bytes: 99)])
        XCTAssertEqual(DuplicateChoice.defaultKeep(group), ["b"])
    }

    func testFavoritesAreAlwaysKept() {
        let group = ImmichDuplicateGroup(duplicateId: "g",
                                         assets: [asset("a", bytes: 10, favorite: true), asset("b", bytes: 99), asset("c", bytes: 5)],
                                         suggestedKeepAssetIds: ["b"])
        XCTAssertEqual(DuplicateChoice.defaultKeep(group), ["a", "b"])
        let resolution = DuplicateChoice.resolution(group, keep: DuplicateChoice.defaultKeep(group))
        XCTAssertEqual(resolution?.keep, ["a", "b"])
        XCTAssertEqual(resolution?.trash, ["c"])
    }

    func testNothingKeptIsNoResolution() {
        let group = ImmichDuplicateGroup(duplicateId: "g", assets: [asset("a", bytes: 1), asset("b", bytes: 2)])
        XCTAssertNil(DuplicateChoice.resolution(group, keep: []))
    }

    func testSuggestionOutsideTheSetIsIgnored() {
        let group = ImmichDuplicateGroup(duplicateId: "g", assets: [asset("a", bytes: 1), asset("b", bytes: 2)],
                                         suggestedKeepAssetIds: ["zzz"])
        XCTAssertEqual(DuplicateChoice.defaultKeep(group), ["b"])
    }

    func testExtraCopiesCountsWhatWouldBeTrashed() {
        let groups = [
            ImmichDuplicateGroup(duplicateId: "1", assets: [asset("a", bytes: 100), asset("b", bytes: 40)]),
            ImmichDuplicateGroup(duplicateId: "2", assets: [asset("c", bytes: 7), asset("d", bytes: 3), asset("e", bytes: 2)],
                                 suggestedKeepAssetIds: ["c"]),
        ]
        let extra = DuplicateChoice.extraCopies(groups)
        XCTAssertEqual(extra.count, 3)
        XCTAssertEqual(extra.bytes, 45)
    }
}

final class DuplicateSameShotTests: XCTestCase {
    private func asset(_ id: String, taken: String?) -> ImmichAsset {
        var exif = ImmichExif(fileSizeInByte: 1, city: nil, state: nil, country: nil)
        exif.dateTimeOriginal = taken
        return ImmichAsset(id: id, type: "IMAGE", originalFileName: id, fileCreatedAt: nil, fileModifiedAt: nil, exifInfo: exif)
    }

    func testSameSecondIsSameShot() {
        let group = ImmichDuplicateGroup(duplicateId: "g", assets: [
            asset("a", taken: "2024-08-30T21:21:52.334+00:00"), asset("b", taken: "2024-08-30T21:21:52+00:00")])
        XCTAssertTrue(DuplicateChoice.isSameShot(group))
    }

    func testDifferentTimesOrMissingDatesAreNot() {
        XCTAssertFalse(DuplicateChoice.isSameShot(ImmichDuplicateGroup(duplicateId: "g", assets: [
            asset("a", taken: "2026-10-28T09:28:42+00:00"), asset("b", taken: "2026-10-28T21:28:43+00:00")])))
        XCTAssertFalse(DuplicateChoice.isSameShot(ImmichDuplicateGroup(duplicateId: "g", assets: [
            asset("a", taken: nil), asset("b", taken: nil)])))
        XCTAssertFalse(DuplicateChoice.isSameShot(ImmichDuplicateGroup(duplicateId: "g", assets: [
            asset("a", taken: "2024-01-01T00:00:00Z"), asset("b", taken: nil)])))
    }
}
