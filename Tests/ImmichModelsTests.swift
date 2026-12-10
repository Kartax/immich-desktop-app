import XCTest
@testable import ImmichDesktop

final class ImmichModelsTests: XCTestCase {
    private func decodeAsset(_ json: String) throws -> ImmichAsset {
        try JSONDecoder().decode(ImmichAsset.self, from: Data(json.utf8))
    }

    /// Asset metadata cached before the optional fields existed must still decode.
    func testDecodesCachedAssetWithoutNewFields() throws {
        let asset = try decodeAsset("""
        {"id":"a1","type":"IMAGE","originalFileName":"a.jpg",
         "fileCreatedAt":"2024-01-02T03:04:05.000Z","fileModifiedAt":null,
         "exifInfo":{"fileSizeInByte":1234,"city":"Bern","state":null,"country":"Switzerland"}}
        """)
        XCTAssertEqual(asset.exifInfo?.fileSizeInByte, 1234)
        XCTAssertNil(asset.isFavorite)
        XCTAssertNil(asset.localDateTime)
        XCTAssertNil(asset.exifInfo?.exifImageWidth)
        XCTAssertNil(asset.displayAspectRatio)
    }

    func testDecodesFullServerAsset() throws {
        let asset = try decodeAsset("""
        {"id":"a2","type":"IMAGE","originalFileName":"b.heic",
         "fileCreatedAt":"2024-06-01T10:00:00.000Z","fileModifiedAt":"2024-06-01T10:00:00.000Z",
         "localDateTime":"2024-06-01T12:00:00.000Z","isFavorite":true,"isArchived":false,
         "visibility":"timeline","width":3000,"height":4000,"duration":null,"thumbhash":"abc",
         "people":[{"id":"p1","name":"Ana","isHidden":false,"thumbnailPath":"/x"}],
         "exifInfo":{"fileSizeInByte":2048,"city":null,"state":null,"country":null,
           "exifImageWidth":4000,"exifImageHeight":3000,"orientation":"6","make":"Apple",
           "model":"iPhone 15","lensModel":"back camera","fNumber":1.8,"exposureTime":"1/120",
           "iso":64,"focalLength":6.86,"latitude":46.95,"longitude":7.44,
           "dateTimeOriginal":"2024-06-01T10:00:00.000Z","timeZone":"Europe/Zurich",
           "description":"","rating":null}}
        """)
        XCTAssertEqual(asset.isFavorite, true)
        XCTAssertEqual(asset.visibility, "timeline")
        XCTAssertEqual(asset.localDateTime, "2024-06-01T12:00:00.000Z")
        XCTAssertEqual(asset.people?.first?.name, "Ana")
        XCTAssertEqual(asset.exifInfo?.fNumber, 1.8)
        XCTAssertEqual(asset.exifInfo?.iso, 64)
        XCTAssertEqual(asset.exifInfo?.latitude, 46.95)
        XCTAssertEqual(try XCTUnwrap(asset.displayAspectRatio), 0.75, accuracy: 0.0001)
    }

    func testAspectRatioFallsBackToExifAndSwapsQuarterTurns() throws {
        func ratio(_ orientation: String?) throws -> Double? {
            let exif = ImmichExif(fileSizeInByte: nil, city: nil, state: nil, country: nil,
                                  exifImageWidth: 4000, exifImageHeight: 3000,
                                  orientation: orientation)
            return ImmichAsset(id: "a", type: "IMAGE", originalFileName: "a.jpg",
                               fileCreatedAt: nil, fileModifiedAt: nil,
                               exifInfo: exif).displayAspectRatio
        }
        XCTAssertEqual(try XCTUnwrap(ratio(nil)), 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(ratio("1")), 4.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(ratio("6")), 3.0 / 4.0, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(ratio("8")), 3.0 / 4.0, accuracy: 0.0001)
    }

    func testZeroDimensionsGiveNoAspectRatio() {
        var asset = ImmichAsset(id: "a", type: "IMAGE", originalFileName: "a.jpg",
                                fileCreatedAt: nil, fileModifiedAt: nil, exifInfo: nil)
        asset.width = 0
        asset.height = 100
        XCTAssertNil(asset.displayAspectRatio)
    }

    func testDecodesAlbumWithAndWithoutCover() throws {
        let old = try JSONDecoder().decode(ImmichAlbum.self, from: Data("""
        {"id":"al1","albumName":"Trip","assetCount":3}
        """.utf8))
        XCTAssertNil(old.albumThumbnailAssetId)
        let new = try JSONDecoder().decode(ImmichAlbum.self, from: Data("""
        {"id":"al2","albumName":"Trip","assetCount":3,"albumThumbnailAssetId":"a9"}
        """.utf8))
        XCTAssertEqual(new.albumThumbnailAssetId, "a9")
    }
}
