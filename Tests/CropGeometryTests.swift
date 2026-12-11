import XCTest
@testable import ImmichDesktop

final class CropGeometryTests: XCTestCase {
    private let bounds = CGSize(width: 4000, height: 3000)

    private func asset(width: Double, height: Double, orientation: String?) -> ImmichAsset {
        var exif = ImmichExif(fileSizeInByte: 1, city: nil, state: nil, country: nil)
        exif.exifImageWidth = width
        exif.exifImageHeight = height
        exif.orientation = orientation
        return ImmichAsset(id: "a", type: "IMAGE", originalFileName: "a.jpg", fileCreatedAt: nil,
                           fileModifiedAt: nil, exifInfo: exif)
    }

    func testOriginalSizeSwapsForQuarterTurnOrientations() {
        XCTAssertEqual(CropGeometry.originalSize(of: asset(width: 4000, height: 3000, orientation: "1"))?.width, 4000)
        let turned = CropGeometry.originalSize(of: asset(width: 4000, height: 3000, orientation: "6"))
        XCTAssertEqual(turned?.width, 3000)
        XCTAssertEqual(turned?.height, 4000)
        XCTAssertNil(CropGeometry.originalSize(of: asset(width: 0, height: 3000, orientation: nil)))
    }

    func testCropIsInsertedFirstAndReplacesTheOldOne() {
        let rotate = AssetEdit(action: "rotate", parameters: ["angle": .number(90)])
        let mirror = AssetEdit(action: "mirror", parameters: ["axis": .string("horizontal")])
        let old = AssetEdit.crop(CropRect(x: 1, y: 1, width: 2, height: 2))
        let new = CropRect(x: 10, y: 20, width: 300, height: 400)
        let edits = CropGeometry.edits([old, rotate, mirror], settingCrop: new)
        XCTAssertEqual(edits, [.crop(new), rotate, mirror])
        XCTAssertEqual(CropGeometry.edits(edits, settingCrop: nil), [rotate, mirror])
    }

    func testRotationKeepsCropFirst() {
        let crop = AssetEdit.crop(CropRect(x: 0, y: 0, width: 5, height: 5))
        let once = CropGeometry.edits([crop], rotatedBy: 270)
        XCTAssertEqual(once.first, crop)
        XCTAssertEqual(once.last?.parameters["angle"], .number(270))
        XCTAssertEqual(CropGeometry.edits(once, rotatedBy: 90), [crop])
    }

    func testEditsRoundTripIntegersAndMirrorAxis() throws {
        let json = #"{"edits":[{"id":"e","action":"crop","parameters":{"x":10,"y":20,"width":300,"height":400}},{"id":"f","action":"mirror","parameters":{"axis":"vertical"}}]}"#
        struct Response: Decodable { let edits: [AssetEdit] }
        let edits = try JSONDecoder().decode(Response.self, from: Data(json.utf8)).edits
        XCTAssertEqual(edits[0].cropRect, CropRect(x: 10, y: 20, width: 300, height: 400))
        XCTAssertEqual(edits[1].parameters["axis"], .string("vertical"))
        let encoded = String(decoding: try JSONEncoder().encode(edits[0]), as: UTF8.self)
        XCTAssertTrue(encoded.contains(#""width":300"#), encoded)
        XCTAssertFalse(encoded.contains("300.0"), encoded)
    }

    func testPixelCropRoundsClampsAndDropsFullFrame() {
        XCTAssertNil(CropGeometry.pixelCrop(CGRect(x: 0, y: 0, width: 4000, height: 3000), imageWidth: 4000, imageHeight: 3000))
        XCTAssertEqual(CropGeometry.pixelCrop(CGRect(x: 10.4, y: -3, width: 4100, height: 100.6), imageWidth: 4000, imageHeight: 3000),
                       CropRect(x: 10, y: 0, width: 3990, height: 101))
    }

    func testFittedCentersTheLargestRect() {
        let square = CropGeometry.fitted(aspect: 1, in: bounds)
        XCTAssertEqual(square, CGRect(x: 500, y: 0, width: 3000, height: 3000))
    }

    func testFreeformResizeKeepsOppositeCornerAndBounds() {
        let rect = CGRect(x: 1000, y: 1000, width: 1000, height: 1000)
        let resized = CropGeometry.resize(rect, dragging: .bottomRight, to: CGPoint(x: 5000, y: 2500),
                                          in: bounds, aspect: nil, minSide: 16)
        XCTAssertEqual(resized, CGRect(x: 1000, y: 1000, width: 3000, height: 1500))
        let collapsed = CropGeometry.resize(rect, dragging: .topLeft, to: CGPoint(x: 3000, y: 3000),
                                            in: bounds, aspect: nil, minSide: 16)
        XCTAssertEqual(collapsed, CGRect(x: 1984, y: 1984, width: 16, height: 16))
    }

    func testAspectResizeStaysInsideBounds() {
        let rect = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let resized = CropGeometry.resize(rect, dragging: .bottomRight, to: CGPoint(x: 4000, y: 3000),
                                          in: bounds, aspect: 16.0 / 9, minSide: 16)
        XCTAssertEqual(resized.width, 4000, accuracy: 0.001)
        XCTAssertEqual(resized.height, 2250, accuracy: 0.001)
        XCTAssertEqual(resized.width / resized.height, 16.0 / 9, accuracy: 0.0001)
    }

    func testMoveStopsAtEdges() {
        let rect = CGRect(x: 100, y: 100, width: 1000, height: 1000)
        XCTAssertEqual(CropGeometry.move(rect, by: CGSize(width: -500, height: 5000), in: bounds),
                       CGRect(x: 0, y: 2000, width: 1000, height: 1000))
    }
}
