import XCTest
@testable import ImmichDesktop

@MainActor
final class CaptionBatchTests: XCTestCase {
    func testDescribesOnlyAssetsWithoutADescription() async {
        var saved: [String: String] = [:]
        var described: [Data] = []
        let batch = CaptionBatch(steps: {
            CaptionBatch.Steps(
                currentDescription: { ["written": "Grandma's birthday", "blank": "  \n"][$0] },
                preview: { Data($0.utf8) },
                describe: { described.append($0); return "  \"A dog on a beach.\" " },
                save: { saved[$0] = $1 })
        })

        XCTAssertTrue(batch.start(assets: ["written", "empty", "blank", "empty"].map(asset)))
        await batch.waitForCompletion()

        XCTAssertEqual(saved, ["empty": "A dog on a beach.", "blank": "A dog on a beach."])
        XCTAssertEqual(described, [Data("empty".utf8), Data("blank".utf8)])
        XCTAssertEqual(batch.totalCount, 3)
        XCTAssertEqual(batch.describedCount, 2)
        XCTAssertEqual(batch.skippedCount, 1)
        XCTAssertTrue(batch.hasResult)
        XCTAssertFalse(batch.isRunning)
        XCTAssertEqual(batch.summary, "Described 2 Assets · 1 already had a description")
    }

    func testAFailureIsRecordedAndTheBatchContinues() async {
        var saved: [String] = []
        let batch = CaptionBatch(steps: {
            CaptionBatch.Steps(
                currentDescription: { _ in nil },
                preview: { id in
                    if id == "broken" { throw URLError(.badServerResponse) }
                    return Data()
                },
                describe: { _ in "A lake." },
                save: { id, _ in saved.append(id) })
        })

        XCTAssertTrue(batch.start(assets: ["broken", "fine"].map(asset)))
        await batch.waitForCompletion()

        XCTAssertEqual(saved, ["fine"])
        XCTAssertEqual(batch.failures.map(\.fileName), ["broken.jpg"])
        XCTAssertEqual(batch.completedCount, 2)
        XCTAssertEqual(batch.summary, "Described 1 Asset · 1 failed")
    }

    func testAnEmptyReplyIsAFailureNotASave() async {
        var saved: [String] = []
        let batch = CaptionBatch(steps: {
            CaptionBatch.Steps(currentDescription: { _ in nil }, preview: { _ in Data() },
                               describe: { _ in " \"\" " }, save: { id, _ in saved.append(id) })
        })

        XCTAssertTrue(batch.start(assets: [asset("a")]))
        await batch.waitForCompletion()

        XCTAssertTrue(saved.isEmpty)
        XCTAssertEqual(batch.failures.count, 1)
    }

    func testCancelStopsBeforeTheNextAsset() async {
        var saved: [String] = []
        var batch: CaptionBatch!
        batch = CaptionBatch(steps: {
            CaptionBatch.Steps(currentDescription: { _ in nil }, preview: { _ in Data() },
                               describe: { _ in "A tree." },
                               save: { id, _ in saved.append(id); batch.cancel() })
        })

        XCTAssertTrue(batch.start(assets: ["first", "second"].map(asset)))
        await batch.waitForCompletion()

        XCTAssertEqual(saved, ["first"])
        XCTAssertTrue(batch.wasCancelled)
        XCTAssertTrue(batch.summary.hasPrefix("Stopped · Described 1 Asset"))
    }

    func testDoesNotStartWithoutAModelOrWhileRunning() async {
        XCTAssertFalse(CaptionBatch(steps: { nil }).start(assets: [asset("a")]))

        let batch = CaptionBatch(steps: {
            CaptionBatch.Steps(currentDescription: { _ in nil }, preview: { _ in Data() },
                               describe: { _ in "x" }, save: { _, _ in })
        })
        XCTAssertFalse(batch.start(assets: []))
        XCTAssertTrue(batch.start(assets: [asset("a")]))
        XCTAssertFalse(batch.start(assets: [asset("b")]))
        await batch.waitForCompletion()
    }

    func testCleanCaption() {
        XCTAssertEqual(CaptionBatch.cleanCaption("Caption: \u{201C}Two kids\n  build a sandcastle.\u{201D}"),
                       "Two kids build a sandcastle.")
        XCTAssertEqual(CaptionBatch.cleanCaption("description: A red barn."), "A red barn.")
        XCTAssertNil(CaptionBatch.cleanCaption("   "))
        XCTAssertNil(CaptionBatch.cleanCaption("\"\""))

        let sentence = "A long sentence about a mountain lake at dawn with mist over the water."
        let long = CaptionBatch.cleanCaption(String(repeating: sentence + " ", count: 10))!
        XCTAssertLessThanOrEqual(long.count, CaptionBatch.maxCaptionLength)
        XCTAssertTrue(long.hasSuffix("."))

        let words = CaptionBatch.cleanCaption(String(repeating: "word ", count: 100))!
        XCTAssertTrue(words.hasSuffix("word…"))
        XCTAssertLessThanOrEqual(words.count, CaptionBatch.maxCaptionLength + 1)
    }

    func testDownscaleCapsTheLongEdge() throws {
        let data = try XCTUnwrap(jpeg(width: 2000, height: 1000))
        let image = try OnDeviceCaptioner.downscaled(data, maxPixels: 500)
        XCTAssertEqual(max(image.width, image.height), 500)
        XCTAssertThrowsError(try OnDeviceCaptioner.downscaled(Data("not an image".utf8)))
    }

    private func asset(_ id: String) -> ImmichAsset {
        ImmichAsset(id: id, type: "IMAGE", originalFileName: "\(id).jpg",
                    fileCreatedAt: nil, fileModifiedAt: nil, exifInfo: nil)
    }

    private func jpeg(width: Int, height: Int) -> Data? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
