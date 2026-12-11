import XCTest
@testable import ImmichDesktop

final class ShortcutPhotosTests: XCTestCase {
    private func asset(_ id: String) -> ImmichAsset {
        ImmichAsset(id: id, type: "IMAGE", originalFileName: "\(id).jpg",
                    fileCreatedAt: nil, fileModifiedAt: nil, exifInfo: nil)
    }

    func testFiltersMapEveryOption() {
        var request = ShortcutPhotos.SearchRequest()
        request.albumID = "album-1"
        request.mediaKind = .video
        request.favoritesOnly = true
        request.takenAfter = Date(timeIntervalSince1970: 0)
        request.takenBefore = Date(timeIntervalSince1970: 86_400)
        let filters = request.filters
        XCTAssertEqual(filters["albumIds"] as? [String], ["album-1"])
        XCTAssertEqual(filters["type"] as? String, "VIDEO")
        XCTAssertEqual(filters["isFavorite"] as? Bool, true)
        XCTAssertEqual(filters["takenAfter"] as? String, "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(filters["takenBefore"] as? String, "1970-01-02T00:00:00.000Z")
    }

    func testDefaultFiltersAreEmptyAndBlankTextIsIgnored() {
        var request = ShortcutPhotos.SearchRequest()
        request.text = "   "
        XCTAssertTrue(request.filters.isEmpty)
        XCTAssertNil(request.trimmedText)
        request.text = " dog "
        XCTAssertEqual(request.trimmedText, "dog")
        request.mediaKind = .photo
        XCTAssertEqual(request.filters["type"] as? String, "IMAGE")
    }

    func testLimitIsClamped() {
        var request = ShortcutPhotos.SearchRequest()
        request.limit = 0
        XCTAssertEqual(request.clampedLimit, 1)
        request.limit = 50_000
        XCTAssertEqual(request.clampedLimit, 1000)
    }

    func testFindReadsPagesUntilLimitAndDropsRepeats() async throws {
        var request = ShortcutPhotos.SearchRequest()
        request.limit = 5
        var requested: [(Int, Int)] = []
        let pages: [Int: ImmichClient.AssetPage] = [
            1: .init(assets: [asset("a"), asset("b"), asset("c")], nextPage: 2, total: nil),
            2: .init(assets: [asset("c"), asset("d"), asset("e"), asset("f")], nextPage: 3, total: nil),
        ]
        let found = try await ShortcutPhotos.find(request) { _, page, size in
            requested.append((page, size))
            return pages[page]!
        }
        XCTAssertEqual(found.map(\.id), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(requested.map(\.0), [1, 2])
        XCTAssertEqual(requested.map(\.1), [5, 5])
    }

    func testFindStopsWhenServerRunsOut() async throws {
        var request = ShortcutPhotos.SearchRequest()
        request.limit = 100
        var calls = 0
        let found = try await ShortcutPhotos.find(request) { _, page, _ in
            calls += 1
            return page == 1
                ? .init(assets: [asset("a")], nextPage: 2, total: nil)
                : .init(assets: [], nextPage: 3, total: nil)
        }
        XCTAssertEqual(found.map(\.id), ["a"])
        XCTAssertEqual(calls, 2)
    }

    func testOutputDirectoryRemovesOldRunsOnly() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutPhotosTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try ShortcutPhotos.outputDirectory(root: root)
        let second = try ShortcutPhotos.outputDirectory(root: root, now: Date().addingTimeInterval(600))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        _ = try ShortcutPhotos.outputDirectory(root: root, now: Date().addingTimeInterval(7200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testUniqueURLNumbersRepeats() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShortcutPhotosTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("IMG.jpg"))
        try Data().write(to: root.appendingPathComponent("IMG 2.jpg"))
        XCTAssertEqual(ShortcutPhotos.uniqueURL(in: root, name: "IMG.jpg").lastPathComponent, "IMG 3.jpg")
        XCTAssertEqual(ShortcutPhotos.uniqueURL(in: root, name: "new.jpg").lastPathComponent, "new.jpg")
    }

    func testPhotoEntityDescribesAsset() {
        var exif = ImmichExif(fileSizeInByte: nil, city: "Orem", state: nil, country: "United States")
        exif.dateTimeOriginal = "2026-12-10T16:52:04.000Z"
        exif.description = "  "
        var asset = ImmichAsset(id: "x", type: "VIDEO", originalFileName: "clip.mov",
                                fileCreatedAt: nil, fileModifiedAt: nil, exifInfo: exif)
        asset.isFavorite = true
        let entity = PhotoEntity(asset)
        XCTAssertEqual(entity.fileName, "clip.mov")
        XCTAssertTrue(entity.isVideo)
        XCTAssertTrue(entity.isFavorite)
        XCTAssertEqual(entity.place, "Orem, United States")
        XCTAssertNil(entity.caption)
        XCTAssertEqual(entity.dateTaken, Date(timeIntervalSince1970: 1_796_921_524))
    }
}
