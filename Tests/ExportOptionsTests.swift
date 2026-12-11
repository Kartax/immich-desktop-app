import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ImmichDesktop

@MainActor
final class ExportOptionsTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExportOptionsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Naming

    func testDateTakenNameUsesLocalWallClockTime() {
        var options = ExportOptions()
        options.naming = .dateTaken
        let asset = makeAsset(name: "IMG_1.HEIC", localDateTime: "2024-05-06T07:08:09.000Z")
        XCTAssertEqual(ExportNaming.stem(for: asset, options: options, index: 0, count: 1),
                       "2024-05-06 07.08.09")
    }

    func testDateTakenFallsBackToOriginalNameWithoutDate() {
        var options = ExportOptions()
        options.naming = .dateTaken
        let asset = makeAsset(name: "IMG_1.HEIC", localDateTime: nil)
        XCTAssertEqual(ExportNaming.stem(for: asset, options: options, index: 0, count: 1), "IMG_1")
    }

    func testSequenceNamePadsToBatchSizeAndSanitizesPrefix() {
        var options = ExportOptions()
        options.naming = .sequence
        options.sequencePrefix = " Trip/2024 "
        let asset = makeAsset(name: "a.jpg")
        XCTAssertEqual(ExportNaming.stem(for: asset, options: options, index: 4, count: 12), "Trip-2024 005")
        XCTAssertEqual(ExportNaming.stem(for: asset, options: options, index: 0, count: 1500), "Trip-2024 0001")
        options.sequencePrefix = ""
        XCTAssertEqual(ExportNaming.stem(for: asset, options: options, index: 1, count: 2), "002")
    }

    func testEditedDownloadTakesServerExtension() {
        XCTAssertEqual(ExportNaming.downloadedExtension(originalFileName: "IMG_1.HEIC",
                                                         suggestedFilename: "IMG_1.jpg"), "jpg")
        XCTAssertEqual(ExportNaming.downloadedExtension(originalFileName: "IMG_1.HEIC",
                                                         suggestedFilename: "IMG_1.heic"), "HEIC")
        XCTAssertEqual(ExportNaming.downloadedExtension(originalFileName: "IMG_1.HEIC",
                                                         suggestedFilename: nil), "HEIC")
    }

    func testOptionsRoundTripThroughDefaults() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ExportOptionsTests-\(UUID().uuidString)"))
        XCTAssertEqual(ExportOptions.load(from: defaults), ExportOptions())
        var options = ExportOptions()
        options.format = .heic
        options.maxPixelSize = 2048
        options.removeLocation = true
        options.save(to: defaults)
        XCTAssertEqual(ExportOptions.load(from: defaults), options)
    }

    // MARK: Processing

    func testPassthroughReturnsInputUntouched() async throws {
        let input = try makeImage(type: .jpeg, width: 40, height: 20, withLocation: true)
        let result = try await ExportProcessor.process(input, fileExtension: "jpg", isVideo: false,
                                                       options: ExportOptions(), workDirectory: root)
        XCTAssertEqual(result.url, input)
        XCTAssertEqual(result.fileExtension, "jpg")
    }

    func testRemoveLocationKeepsJPEGSizeAndDropsGPS() async throws {
        let input = try makeImage(type: .jpeg, width: 400, height: 200, withLocation: true)
        XCTAssertTrue(hasLocation(input))
        var options = ExportOptions()
        options.removeLocation = true
        let result = try await ExportProcessor.process(input, fileExtension: "jpg", isVideo: false,
                                                       options: options, workDirectory: root)
        XCTAssertNotEqual(result.url, input)
        XCTAssertEqual(result.fileExtension, "jpg")
        XCTAssertFalse(hasLocation(result.url))
        XCTAssertEqual(pixelSize(result.url), [400, 200])
    }

    func testRemoveLocationFromHEIC() async throws {
        let input = try makeImage(type: .heic, width: 120, height: 80, withLocation: true)
        XCTAssertTrue(hasLocation(input))
        var options = ExportOptions()
        options.removeLocation = true
        let result = try await ExportProcessor.process(input, fileExtension: "HEIC", isVideo: false,
                                                       options: options, workDirectory: root)
        XCTAssertEqual(result.fileExtension, "HEIC")
        XCTAssertEqual(typeOf(result.url), UTType.heic.identifier)
        XCTAssertFalse(hasLocation(result.url))
    }

    func testConvertAndShrinkKeepsLocationUnlessAsked() async throws {
        let input = try makeImage(type: .png, width: 400, height: 200, withLocation: true)
        var options = ExportOptions()
        options.format = .jpeg
        options.maxPixelSize = 100
        let result = try await ExportProcessor.process(input, fileExtension: "png", isVideo: false,
                                                       options: options, workDirectory: root)
        XCTAssertEqual(result.fileExtension, "jpg")
        XCTAssertEqual(typeOf(result.url), UTType.jpeg.identifier)
        XCTAssertEqual(pixelSize(result.url), [100, 50])
        XCTAssertTrue(hasLocation(result.url))
    }

    func testSmallImageIsNotEnlarged() async throws {
        let input = try makeImage(type: .jpeg, width: 60, height: 30, withLocation: false)
        var options = ExportOptions()
        options.maxPixelSize = 1024
        options.format = .png
        let result = try await ExportProcessor.process(input, fileExtension: "jpg", isVideo: false,
                                                       options: options, workDirectory: root)
        XCTAssertEqual(pixelSize(result.url), [60, 30])
        XCTAssertEqual(typeOf(result.url), UTType.png.identifier)
    }

    func testVideoIgnoresFormatAndSize() async throws {
        let input = root.appendingPathComponent("clip")
        try Data("not really a video".utf8).write(to: input)
        var options = ExportOptions()
        options.format = .jpeg
        options.maxPixelSize = 1024
        let result = try await ExportProcessor.process(input, fileExtension: "mov", isVideo: true,
                                                       options: options, workDirectory: root)
        XCTAssertEqual(result.url, input)
    }

    func testVideoLocationRemovalRejectsUnsupportedContainer() async throws {
        let input = root.appendingPathComponent("clip")
        try Data("x".utf8).write(to: input)
        var options = ExportOptions()
        options.removeLocation = true
        do {
            _ = try await ExportProcessor.process(input, fileExtension: "avi", isVideo: true,
                                                  options: options, workDirectory: root)
            XCTFail("expected an error")
        } catch let error as ExportProcessor.ExportError {
            guard case .locationNotRemovable("avi") = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: Batch

    func testBatchRequestsEditedVersionAndAppliesOptions() async throws {
        let destination = root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let png = try makeImage(type: .png, width: 300, height: 100, withLocation: true)
        let pngData = try Data(contentsOf: png)
        let editedFlags = EditedFlags()
        let batch = DownloadBatch(transfer: { _, edited, temporaryURL in
            await editedFlags.append(edited)
            try pngData.write(to: temporaryURL)
            return (temporaryURL, "IMG_1.png")
        })
        var options = ExportOptions()
        options.version = .edited
        options.format = .jpeg
        options.removeLocation = true
        options.naming = .sequence
        options.sequencePrefix = "Trip"
        let assets = [makeAsset(id: "a", name: "IMG_1.HEIC"), makeAsset(id: "b", name: "IMG_2.HEIC")]

        XCTAssertTrue(batch.start(assets: assets, destination: destination, options: options))
        while batch.phase == .running { try await Task.sleep(nanoseconds: 10_000_000) }

        let flags = await editedFlags.values
        XCTAssertEqual(flags, [true, true])
        XCTAssertEqual(batch.result?.failures, [])
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted()
        XCTAssertEqual(names, ["Trip 001.jpg", "Trip 002.jpg"])
        let first = destination.appendingPathComponent("Trip 001.jpg")
        XCTAssertEqual(typeOf(first), UTType.jpeg.identifier)
        XCTAssertFalse(hasLocation(first))
    }

    // MARK: Helpers

    private actor EditedFlags {
        var values: [Bool] = []
        func append(_ value: Bool) { values.append(value) }
    }

    private func makeAsset(id: String = "asset", name: String,
                           localDateTime: String? = nil) -> ImmichAsset {
        var asset = ImmichAsset(id: id, type: "IMAGE", originalFileName: name,
                                fileCreatedAt: nil, fileModifiedAt: nil, exifInfo: nil)
        asset.localDateTime = localDateTime
        return asset
    }

    private func makeImage(type: UTType, width: Int, height: Int, withLocation: Bool) throws -> URL {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let url = root.appendingPathComponent("source-\(UUID().uuidString)")
            .appendingPathExtension(type.preferredFilenameExtension ?? "img")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            url as CFURL, type.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [:]
        if withLocation {
            properties[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 52.52, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 13.40, kCGImagePropertyGPSLongitudeRef: "E",
            ] as [CFString: Any]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func hasLocation(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        if let gps = properties?[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           gps[kCGImagePropertyGPSLatitude] != nil { return true }
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return false }
        var found = false
        CGImageMetadataEnumerateTagsUsingBlock(metadata, nil,
                                               [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) { _, tag in
            if (CGImageMetadataTagCopyName(tag) as String?)?.hasPrefix("GPSL") == true { found = true }
            return true
        }
        return found
    }

    private func pixelSize(_ url: URL) -> [Int] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return [] }
        return [properties[kCGImagePropertyPixelWidth] as? Int ?? 0,
                properties[kCGImagePropertyPixelHeight] as? Int ?? 0]
    }

    private func typeOf(_ url: URL) -> String? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceGetType($0) as String? }
    }
}
