import ImageIO
import XCTest
@testable import ImmichDesktop

final class WidgetPhotosTests: XCTestCase {
    private func asset(_ id: String, type: String = "IMAGE", city: String? = nil,
                       local: String? = nil) -> ImmichAsset {
        var asset = ImmichAsset(id: id, type: type, originalFileName: "\(id).jpg",
                                fileCreatedAt: nil, fileModifiedAt: nil,
                                exifInfo: ImmichExif(fileSizeInByte: nil, city: city, state: nil, country: nil))
        asset.localDateTime = local
        return asset
    }

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    func testURLRoundTrip() {
        let url = WidgetPhotos.url(forAsset: "1d4f-ab")
        XCTAssertEqual(url.absoluteString, "immichdesktop://asset/1d4f-ab")
        XCTAssertEqual(WidgetPhotos.assetID(from: url), "1d4f-ab")
        XCTAssertNil(WidgetPhotos.assetID(from: URL(string: "immichdesktop://album/x")!))
        XCTAssertNil(WidgetPhotos.assetID(from: URL(string: "https://asset/x")!))
        XCTAssertNil(WidgetPhotos.assetID(from: URL(string: "immichdesktop://asset/a/b")!))
        XCTAssertNil(WidgetPhotos.assetID(from: URL(string: "immichdesktop://asset/")!))
    }

    func testMemoryPicksUseNewestDayNotInFuture() {
        let now = date("2026-12-10T18:00:00Z")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let memories = [
            ImmichMemory(id: "old", type: "on_this_day", memoryAt: "2026-12-09T00:00:00.000Z",
                         data: .init(year: 2020), assets: [asset("o1")]),
            ImmichMemory(id: "a", type: "on_this_day", memoryAt: "2026-12-10T00:00:00.000Z",
                         data: .init(year: 2023), assets: [asset("a1", city: "Orem"), asset("v", type: "VIDEO")]),
            ImmichMemory(id: "b", type: "on_this_day", memoryAt: "2026-12-10T00:00:00.000Z",
                         data: .init(year: 2025), assets: [asset("b1"), asset("a1")]),
            ImmichMemory(id: "future", type: "on_this_day", memoryAt: "2026-12-20T00:00:00.000Z",
                         data: .init(year: 2021), assets: [asset("f1")]),
        ]
        let picks = WidgetPhotos.memoryPicks(memories, now: now, calendar: calendar)
        XCTAssertEqual(picks.map(\.assetID), ["a1", "b1"])
        XCTAssertEqual(picks.map(\.title), ["3 years ago", "1 year ago"])
        XCTAssertEqual(picks.first?.subtitle, "Orem")
    }

    func testNoMemoriesGivesNoPicks() {
        XCTAssertEqual(WidgetPhotos.memoryPicks([]), [])
    }

    func testPicksSkipVideosAndRepeats() {
        let picks = WidgetPhotos.picks(from: [asset("a"), asset("v", type: "VIDEO"), asset("a"), asset("b")])
        XCTAssertEqual(picks.map(\.assetID), ["a", "b"])
    }

    func testSubtitleUsesWallClockDateAndCity() {
        let pick = WidgetPhotos.subtitle(for: asset("a", city: "Provo", local: "2023-12-10T23:30:00.000Z"))
        XCTAssertNotNil(pick)
        XCTAssertTrue(pick!.hasSuffix(" · Provo"))
        XCTAssertTrue(pick!.contains("10"))
        XCTAssertNil(WidgetPhotos.subtitle(for: asset("b")))
    }

    func testRotationStartsAtDailyOffsetAndWraps() {
        let pool = ["a", "b", "c"].map { WidgetPhotos.Pick(assetID: $0, title: nil, subtitle: nil) }
        let day4 = Date(timeIntervalSince1970: 4 * 86_400 + 100)
        XCTAssertEqual(WidgetPhotos.rotation(pool, count: 6, now: day4).map(\.assetID), ["b", "c", "a"])
        XCTAssertEqual(WidgetPhotos.rotation(pool, count: 2, now: day4).map(\.assetID), ["b", "c"])
        XCTAssertEqual(WidgetPhotos.rotation([], count: 3), [])
    }

    func testDownscaledJPEGIsSmallAndUpright() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 1200, height: 600, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let output = try XCTUnwrap(WidgetPhotos.downscaledJPEG(data as Data, maxPixel: 300))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(output as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 300)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 150)
        XCTAssertNil(WidgetPhotos.downscaledJPEG(Data("nope".utf8), maxPixel: 300))
    }
}
