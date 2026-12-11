import XCTest
@testable import ImmichDesktop

final class AssetInfoFormatTests: XCTestCase {
    private func asset(local: String? = nil, width: Double? = nil, height: Double? = nil,
                       exif: ImmichExif? = nil) -> ImmichAsset {
        ImmichAsset(id: "a", type: "IMAGE", originalFileName: "a.jpg", fileCreatedAt: nil,
                    fileModifiedAt: nil, exifInfo: exif, localDateTime: local,
                    width: width, height: height)
    }

    private func exif(size: Int? = nil, city: String? = nil, state: String? = nil,
                      country: String? = nil) -> ImmichExif {
        ImmichExif(fileSizeInByte: size, city: city, state: state, country: country)
    }

    func testCaptureDateUsesTheLocalWallClock() {
        var e = exif()
        e.timeZone = "America/Denver"
        let date = AssetInfoFormat.captureDate(asset(local: "2025-12-09T23:30:00.000Z", exif: e))
        XCTAssertEqual(date?.day, "Tue, Dec 9, 2025")
        XCTAssertEqual(date?.time, "11:30 PM · America/Denver")
        XCTAssertEqual(AssetInfoFormat.captureDate(asset(local: "2024-06-01T12:00:00Z"))?.time, "12:00 PM")
        XCTAssertNil(AssetInfoFormat.captureDate(asset()))
    }

    func testFileSummarySwapsQuarterTurnedExifDimensions() {
        var e = exif(size: 3_000_000)
        e.exifImageWidth = 4032
        e.exifImageHeight = 3024
        e.orientation = "6"
        let summary = AssetInfoFormat.fileSummary(asset(exif: e))
        XCTAssertTrue(summary?.hasPrefix("12.2 MP · 3024 × 4032 · ") == true, summary ?? "nil")
        XCTAssertEqual(AssetInfoFormat.fileSummary(asset(width: 100, height: 50)), "100 × 50")
        XCTAssertNil(AssetInfoFormat.fileSummary(asset()))
    }

    func testCameraDropsARepeatedMake() {
        var e = exif()
        e.make = "Canon"
        e.model = "Canon EOS R5"
        XCTAssertEqual(AssetInfoFormat.camera(e), "Canon EOS R5")
        e.make = "Apple"
        e.model = "iPhone 15 Pro"
        XCTAssertEqual(AssetInfoFormat.camera(e), "Apple iPhone 15 Pro")
        e.model = nil
        XCTAssertEqual(AssetInfoFormat.camera(e), "Apple")
        XCTAssertNil(AssetInfoFormat.camera(exif()))
    }

    func testSettingsLeaveOutUnknownValues() {
        var e = exif()
        e.fNumber = 1.8
        e.exposureTime = "1/120"
        e.focalLength = 24
        e.iso = 100
        XCTAssertEqual(AssetInfoFormat.settings(e), "ƒ/1.8 · 1/120 s · 24 mm · ISO 100")
        e.exposureTime = nil
        e.iso = 0
        XCTAssertEqual(AssetInfoFormat.settings(e), "ƒ/1.8 · 24 mm")
        XCTAssertNil(AssetInfoFormat.settings(exif()))
    }

    func testPlaceSkipsMissingParts() {
        XCTAssertEqual(AssetInfoFormat.place(exif(city: "Bern", country: "Switzerland"))?.title, "Bern")
        XCTAssertEqual(AssetInfoFormat.place(exif(city: "Bern", country: "Switzerland"))?.subtitle, "Switzerland")
        XCTAssertEqual(AssetInfoFormat.place(exif(city: "", country: "Japan"))?.title, "Japan")
        XCTAssertNil(AssetInfoFormat.place(exif(city: "", country: "Japan"))?.subtitle)
        XCTAssertNil(AssetInfoFormat.place(exif()))
    }
}

final class AssetChangeTests: XCTestCase {
    private typealias Model = GalleryViewModel

    @MainActor
    func testWhichListsAChangedAssetLeaves() {
        XCTAssertTrue(Model.removes(.archive(true), from: .timeline))
        XCTAssertTrue(Model.removes(.archive(true), from: .favorites))
        XCTAssertTrue(Model.removes(.archive(true), from: .recentlyAdded))
        XCTAssertFalse(Model.removes(.favorite(false), from: .recentlyAdded))
        XCTAssertTrue(Model.removes(.archive(true), from: .mediaType(.video)))
        XCTAssertFalse(Model.removes(.favorite(false), from: .mediaType(.livePhoto)))
        XCTAssertTrue(Model.removes(.archive(true), from: .search(query: "car")))
        XCTAssertFalse(Model.removes(.archive(true), from: .album(id: "x")))
        XCTAssertFalse(Model.removes(.archive(true), from: .archive))
        XCTAssertTrue(Model.removes(.archive(false), from: .archive))
        XCTAssertFalse(Model.removes(.archive(false), from: .timeline))
        XCTAssertTrue(Model.removes(.favorite(false), from: .favorites))
        XCTAssertFalse(Model.removes(.favorite(true), from: .favorites))
        XCTAssertFalse(Model.removes(.favorite(false), from: .timeline))
        XCTAssertTrue(Model.removes(.restore, from: .trash))
        XCTAssertTrue(Model.removes(.deletePermanently, from: .trash))
        XCTAssertFalse(Model.removes(.favorite(true), from: .trash))
        XCTAssertTrue(Model.removes(.removeFromAlbum(id: "a"), from: .album(id: "a")))
        XCTAssertFalse(Model.removes(.removeFromAlbum(id: "a"), from: .album(id: "b")))
        XCTAssertFalse(Model.removes(.removeFromAlbum(id: "a"), from: .timeline))
    }
}

final class AssetEditTests: XCTestCase {
    func testRotationAnglesWrapIntoOneTurn() {
        XCTAssertEqual(ImmichClient.normalizedAngle(0 + 270), 270)
        XCTAssertEqual(ImmichClient.normalizedAngle(270 + 90), 0)
        XCTAssertEqual(ImmichClient.normalizedAngle(180 + 270), 90)
        XCTAssertEqual(ImmichClient.normalizedAngle(-90), 270)
    }
}
