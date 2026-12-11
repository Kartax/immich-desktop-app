import XCTest
@testable import ImmichDesktop

final class OfflineAlbumsTests: XCTestCase {
    func testPinAndUnpinBumpRevisionOnlyOnChange() {
        var offline = OfflineAlbums()
        XCTAssertTrue(offline.set("a", pinned: true))
        XCTAssertFalse(offline.set("a", pinned: true))
        XCTAssertTrue(offline.isPinned("a"))
        XCTAssertEqual(offline.revision, 1)

        XCTAssertFalse(offline.set("b", pinned: false))
        XCTAssertTrue(offline.set("a", pinned: false))
        XCTAssertFalse(offline.isPinned("a"))
        XCTAssertEqual(offline.revision, 2)
    }

    func testUnpinnedAlbumStaysReportable() {
        var offline = OfflineAlbums()
        offline.set("a", pinned: true)
        offline.set("b", pinned: true)
        offline.set("a", pinned: false)
        XCTAssertEqual(offline.reportable, ["a", "b"])
        XCTAssertEqual(offline.pinned, ["b"])
    }

    func testTouchedListIsCappedButPinsAreKept() {
        var offline = OfflineAlbums()
        for index in 0..<(OfflineAlbums.touchedLimit + 20) {
            offline.set("album-\(index)", pinned: true)
        }
        XCTAssertEqual(offline.touched.count, OfflineAlbums.touchedLimit)
        XCTAssertEqual(offline.touched.first, "album-20")
        XCTAssertEqual(offline.pinned.count, OfflineAlbums.touchedLimit + 20)
        XCTAssertTrue(offline.reportable.contains("album-0"))
    }

    func testRetouchMovesAlbumToNewest() {
        var offline = OfflineAlbums()
        offline.set("a", pinned: true)
        offline.set("b", pinned: true)
        offline.set("a", pinned: false)
        XCTAssertEqual(offline.touched, ["b", "a"])
    }

    func testCodableRoundTrip() throws {
        var offline = OfflineAlbums()
        offline.set("a", pinned: true)
        offline.set("b", pinned: true)
        offline.set("b", pinned: false)
        let decoded = try JSONDecoder().decode(OfflineAlbums.self, from: JSONEncoder().encode(offline))
        XCTAssertEqual(decoded, offline)
    }
}
