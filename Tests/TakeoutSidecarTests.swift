import XCTest
@testable import ImmichDesktop

final class TakeoutSidecarTests: XCTestCase {
    private func match(_ media: String, among json: [String]) -> String? {
        var available: [String: String] = [:]
        for name in json { available[name.lowercased()] = name }
        return TakeoutSidecar.match(for: media, in: available)
    }

    func testPlainSidecar() {
        XCTAssertEqual(match("IMG_1234.jpg", among: ["IMG_1234.jpg.json"]), "IMG_1234.jpg.json")
    }

    func testLookupIgnoresCase() {
        XCTAssertEqual(match("IMG_1234.JPG", among: ["img_1234.jpg.json"]), "img_1234.jpg.json")
    }

    func testSupplementalMetadataAndEveryTruncationOfIt() {
        let suffix = TakeoutSidecar.supplementalSuffix
        for length in 1...suffix.count {
            let json = "IMG_1234.jpg.\(suffix.prefix(length)).json"
            XCTAssertEqual(match("IMG_1234.jpg", among: [json]), json, json)
        }
    }

    func testNamedSuppl() {
        XCTAssertEqual(match("IMG_1234.jpg", among: ["IMG_1234.jpg.suppl.json"]), "IMG_1234.jpg.suppl.json")
    }

    func testCutInsideTheExtension() {
        XCTAssertEqual(match("IMG_1234.jpg", among: ["IMG_1234.j.json"]), "IMG_1234.j.json")
        XCTAssertEqual(match("IMG_1234.jpeg", among: ["IMG_1234.jpe.json"]), "IMG_1234.jpe.json")
    }

    func testLongNamesAreCutToTheLimit() {
        let name = "a_really_long_original_file_name_from_a_phone_1234567.jpg"
        XCTAssertGreaterThan(name.count, TakeoutSidecar.maxStemLength)
        let cutOld = String(name.prefix(TakeoutSidecar.maxStemLength)) + ".json"
        XCTAssertEqual(match(name, among: [cutOld]), cutOld)
        let cutNew = String((name + ".supplemental-metadata").prefix(TakeoutSidecar.maxStemLength)) + ".json"
        XCTAssertEqual(match(name, among: [cutNew]), cutNew)
    }

    func testMediumNameWhoseSupplementalSuffixIsCut() {
        // 40 characters leave room for only "." + 5 characters of the suffix.
        let name = String(repeating: "x", count: 36) + ".jpg"
        let json = String((name + ".supplemental-metadata").prefix(46)) + ".json"
        XCTAssertEqual(match(name, among: [json]), json)
    }

    func testDuplicateCounterMovesBehindTheExtension() {
        XCTAssertEqual(match("name(1).jpg", among: ["name.jpg(1).json"]), "name.jpg(1).json")
        XCTAssertEqual(match("name(12).jpg", among: ["name.jpg(12).json"]), "name.jpg(12).json")
    }

    func testDuplicateCounterWithSupplementalSuffix() {
        XCTAssertEqual(match("name(1).jpg", among: ["name.jpg.supplemental-metadata(1).json"]),
                       "name.jpg.supplemental-metadata(1).json")
        XCTAssertEqual(match("name(2).jpg", among: ["name.jpg.supplemental-meta(2).json"]),
                       "name.jpg.supplemental-meta(2).json")
    }

    func testDuplicateKeepingItsCounterInTheSidecarName() {
        XCTAssertEqual(match("name(1).jpg", among: ["name(1).jpg.json"]), "name(1).jpg.json")
    }

    func testDuplicateDoesNotTakeTheOriginalsSidecar() {
        XCTAssertNil(match("name(1).jpg", among: ["name.jpg.json"]))
        XCTAssertNil(match("name.jpg", among: ["name(1).jpg.json", "name.jpg(1).json"]))
    }

    func testDuplicatesPickTheirOwnSidecar() {
        let json = ["name.jpg.json", "name.jpg(1).json", "name.jpg(2).json"]
        XCTAssertEqual(match("name.jpg", among: json), "name.jpg.json")
        XCTAssertEqual(match("name(1).jpg", among: json), "name.jpg(1).json")
        XCTAssertEqual(match("name(2).jpg", among: json), "name.jpg(2).json")
    }

    func testEditedCopyUsesTheOriginalsSidecar() {
        XCTAssertEqual(match("IMG_1234-edited.jpg", among: ["IMG_1234.jpg.json"]), "IMG_1234.jpg.json")
        XCTAssertEqual(match("IMG_1234-edited.jpg", among: ["IMG_1234.jpg.supplemental-metadata.json"]),
                       "IMG_1234.jpg.supplemental-metadata.json")
        XCTAssertEqual(match("IMG_1234-bearbeitet.jpg", among: ["IMG_1234.jpg.json"]), "IMG_1234.jpg.json")
    }

    func testEditedCopyPrefersItsOwnSidecarWhenPresent() {
        let json = ["IMG_1234.jpg.json", "IMG_1234-edited.jpg.json"]
        XCTAssertEqual(match("IMG_1234-edited.jpg", among: json), "IMG_1234-edited.jpg.json")
    }

    func testEditedCopyWithCounter() {
        XCTAssertEqual(match("IMG_1234-edited(1).jpg", among: ["IMG_1234.jpg(1).json"]), "IMG_1234.jpg(1).json")
    }

    func testLivePhotoVideoSharesTheStillsSidecar() {
        XCTAssertEqual(match("IMG_1234.MP4", among: ["IMG_1234.HEIC.json"]), "IMG_1234.HEIC.json")
        XCTAssertEqual(match("IMG_1234.mov", among: ["IMG_1234.jpg.json"]), "IMG_1234.jpg.json")
    }

    func testNoFalsePositives() {
        XCTAssertNil(match("IMG_1.jpg", among: ["IMG_10.jpg.json", "IMG_1.png.json", "IMG_.jpg.json"]))
        XCTAssertNil(match("IMG_1234.jpg", among: ["metadata.json", "print-subscriptions.json"]))
        XCTAssertNil(match("IMG_1234.jpg", among: []))
        XCTAssertNil(match("IMG_1234.jpg", among: ["IMG_1234.jpg.other.json"]))
    }

    func testMovingCounter() {
        XCTAssertEqual(TakeoutSidecar.movingCounter(in: "a(1).jpg")?.name, "a.jpg")
        XCTAssertEqual(TakeoutSidecar.movingCounter(in: "a(1).jpg")?.counter, "(1)")
        XCTAssertEqual(TakeoutSidecar.movingCounter(in: "a(1)")?.name, "a")
        XCTAssertNil(TakeoutSidecar.movingCounter(in: "a(x).jpg"))
        XCTAssertNil(TakeoutSidecar.movingCounter(in: "(1).jpg"))
        XCTAssertNil(TakeoutSidecar.movingCounter(in: "a().jpg"))
        XCTAssertNil(TakeoutSidecar.movingCounter(in: "a.jpg"))
    }

    func testRemovingEditedMarker() {
        XCTAssertEqual(TakeoutSidecar.removingEditedMarker(from: "IMG-edited.jpg"), "IMG.jpg")
        XCTAssertEqual(TakeoutSidecar.removingEditedMarker(from: "IMG-edited(2).jpg"), "IMG(2).jpg")
        XCTAssertNil(TakeoutSidecar.removingEditedMarker(from: "IMG.jpg"))
        XCTAssertNil(TakeoutSidecar.removingEditedMarker(from: "-edited.jpg"))
    }
}

final class TakeoutMetadataTests: XCTestCase {
    private func parse(_ json: String) -> TakeoutMetadata? { TakeoutMetadata(json: Data(json.utf8)) }

    func testFullSidecar() throws {
        let meta = try XCTUnwrap(parse("""
        {"title":"IMG_1.jpg","description":" Sunset ","photoTakenTime":{"timestamp":"1560000000","formatted":"x"},
         "geoData":{"latitude":48.85,"longitude":2.35,"altitude":0.0},
         "favorited":true,"archived":true,"trashed":true}
        """))
        XCTAssertEqual(meta.takenAt, Date(timeIntervalSince1970: 1_560_000_000))
        XCTAssertEqual(meta.latitude, 48.85)
        XCTAssertEqual(meta.longitude, 2.35)
        XCTAssertEqual(meta.description, "Sunset")
        XCTAssertTrue(meta.favorited && meta.archived && meta.trashed)
    }

    func testZeroZeroMeansNoLocationAndFallsBackToExifGeo() throws {
        let none = try XCTUnwrap(parse(#"{"geoData":{"latitude":0.0,"longitude":0.0},"geoDataExif":{"latitude":0.0,"longitude":0.0}}"#))
        XCTAssertFalse(none.hasLocation)
        let exifOnly = try XCTUnwrap(parse(#"{"geoData":{"latitude":0.0,"longitude":0.0},"geoDataExif":{"latitude":-33.9,"longitude":151.2}}"#))
        XCTAssertEqual(exifOnly.latitude, -33.9)
        XCTAssertEqual(exifOnly.longitude, 151.2)
    }

    func testOutOfRangeLocationIsIgnored() throws {
        XCTAssertFalse(try XCTUnwrap(parse(#"{"geoData":{"latitude":999,"longitude":2}}"#)).hasLocation)
    }

    func testDefaultsAndNumericTimestamp() throws {
        let meta = try XCTUnwrap(parse(#"{"photoTakenTime":{"timestamp":1560000000},"description":""}"#))
        XCTAssertEqual(meta.takenAt, Date(timeIntervalSince1970: 1_560_000_000))
        XCTAssertNil(meta.description)
        XCTAssertFalse(meta.favorited || meta.archived || meta.trashed)
        XCTAssertNil(try XCTUnwrap(parse(#"{"photoTakenTime":{"timestamp":"0"}}"#)).takenAt)
    }

    func testRejectsNonJSON() {
        XCTAssertNil(parse("not json"))
        XCTAssertNil(parse("[1,2]"))
    }
}

final class TakeoutAlbumTests: XCTestCase {
    func testYearFoldersAreNotAlbums() {
        XCTAssertTrue(TakeoutAlbum.isYearFolder("Photos from 2021"))
        XCTAssertTrue(TakeoutAlbum.isYearFolder("Fotos von 1999"))
        XCTAssertTrue(TakeoutAlbum.isYearFolder("Photos de 2020"))
        XCTAssertFalse(TakeoutAlbum.isYearFolder("Summer 2021"))
        XCTAssertFalse(TakeoutAlbum.isYearFolder("Photos from the trip"))
        XCTAssertFalse(TakeoutAlbum.isYearFolder("2021"))
        XCTAssertFalse(TakeoutAlbum.isYearFolder("Photos from 3021"))
    }

    func testAlbumName() {
        XCTAssertEqual(TakeoutAlbum.albumName(title: "Italy", folderName: "Italy"), "Italy")
        XCTAssertEqual(TakeoutAlbum.albumName(title: "Italy 2019", folderName: "Italy 2019"), "Italy 2019")
        XCTAssertNil(TakeoutAlbum.albumName(title: "Photos from 2019", folderName: "Photos from 2019"))
        XCTAssertNil(TakeoutAlbum.albumName(title: "Anything", folderName: "Photos from 2019"))
        XCTAssertNil(TakeoutAlbum.albumName(title: nil, folderName: "Untitled"))
        XCTAssertNil(TakeoutAlbum.albumName(title: "", folderName: "Untitled"))
    }

    func testTitleFromMetadata() {
        XCTAssertEqual(TakeoutAlbum.title(fromMetadata: Data(#"{"title":" Trip "}"#.utf8)), "Trip")
        XCTAssertNil(TakeoutAlbum.title(fromMetadata: Data(#"{"title":""}"#.utf8)))
        XCTAssertNil(TakeoutAlbum.title(fromMetadata: Data("x".utf8)))
    }
}
