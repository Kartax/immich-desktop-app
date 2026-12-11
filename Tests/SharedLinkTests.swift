import XCTest
@testable import ImmichDesktop

final class SharedLinkTests: XCTestCase {
    private let web = URL(string: "https://photos.example.com")!

    private func decode(_ json: String) throws -> ImmichSharedLink {
        try JSONDecoder().decode(ImmichSharedLink.self, from: Data(json.utf8))
    }

    func testDecodesServerResponseAndBuildsKeyURL() throws {
        let link = try decode(#"""
        {"id":"l1","key":"abc123","type":"INDIVIDUAL","description":null,"password":null,"userId":"u",
         "createdAt":"2026-12-10T10:00:00.000Z","expiresAt":"2026-12-11T10:00:00.000Z","slug":null,
         "allowUpload":false,"allowDownload":false,"showMetadata":true,
         "assets":[{"id":"a1","type":"IMAGE","originalFileName":"IMG_1.HEIC"}]}
        """#)
        XCTAssertEqual(link.url(webBase: web).absoluteString, "https://photos.example.com/share/abc123")
        XCTAssertEqual(link.title, "IMG_1.HEIC")
        XCTAssertEqual(link.coverAssetID, "a1")
        XCTAssertFalse(link.hasPassword)
        XCTAssertFalse(link.allowDownload)
        XCTAssertTrue(link.isExpired(now: ImmichSharedLink.parseDate("2026-12-12T00:00:00Z")!))
        XCTAssertFalse(link.isExpired(now: ImmichSharedLink.parseDate("2026-12-10T12:00:00Z")!))
    }

    func testSlugURLAndAlbumTitle() throws {
        let link = try decode(#"""
        {"id":"l2","key":"k","type":"ALBUM","slug":"trip","password":"secret","assets":[],"allowDownload":true,"showMetadata":true,
         "album":{"id":"al","albumName":"Utah","assetCount":3,"albumThumbnailAssetId":"t"}}
        """#)
        XCTAssertEqual(link.url(webBase: web).absoluteString, "https://photos.example.com/s/trip")
        XCTAssertEqual(link.title, "Utah")
        XCTAssertEqual(link.coverAssetID, "t")
        XCTAssertTrue(link.hasPassword)
        XCTAssertNil(link.expiry)
    }

    func testBodyForAssetsWithOptions() {
        var options = SharedLinkOptions()
        options.description = "  Car photos "
        options.password = "pw"
        options.allowDownload = false
        options.expiresAt = Date(timeIntervalSince1970: 0)
        let body = ImmichClient.sharedLinkBody(for: .assets(ids: ["a", "b"]), options: options)
        XCTAssertEqual(body["type"] as? String, "INDIVIDUAL")
        XCTAssertEqual(body["assetIds"] as? [String], ["a", "b"])
        XCTAssertEqual(body["description"] as? String, "Car photos")
        XCTAssertEqual(body["password"] as? String, "pw")
        XCTAssertEqual(body["allowDownload"] as? Bool, false)
        XCTAssertEqual(body["expiresAt"] as? String, "1970-01-01T00:00:00.000Z")
        XCTAssertNil(body["albumId"])
    }

    func testBodyForAlbumLeavesOptionalFieldsOut() {
        let body = ImmichClient.sharedLinkBody(for: .album(id: "al"), options: SharedLinkOptions())
        XCTAssertEqual(body["type"] as? String, "ALBUM")
        XCTAssertEqual(body["albumId"] as? String, "al")
        XCTAssertNil(body["description"])
        XCTAssertNil(body["password"])
        XCTAssertNil(body["expiresAt"])
        XCTAssertNil(body["assetIds"])
    }
}
