import XCTest
@testable import ImmichDesktop

final class GridNavigationTests: XCTestCase {
    private typealias Tile = GridNavigation.Tile

    // Row 0: a [0,300]  b [302,500]  c [502,1000]
    // Row 1: d [0,600]  e [602,1000]
    // Row 2: f [0,200]
    private let rows: [[Tile]] = [
        [Tile(id: "a", minX: 0, maxX: 300), Tile(id: "b", minX: 302, maxX: 500),
         Tile(id: "c", minX: 502, maxX: 1000)],
        [Tile(id: "d", minX: 0, maxX: 600), Tile(id: "e", minX: 602, maxX: 1000)],
        [Tile(id: "f", minX: 0, maxX: 200)],
    ]

    func testLeftAndRightFollowReadingOrderAcrossRows() {
        XCTAssertEqual(GridNavigation.move(from: "b", .right, rows: rows), "c")
        XCTAssertEqual(GridNavigation.move(from: "c", .right, rows: rows), "d")
        XCTAssertEqual(GridNavigation.move(from: "d", .left, rows: rows), "c")
    }

    func testUpAndDownPickTheTileDirectlyAboveOrBelow() {
        XCTAssertEqual(GridNavigation.move(from: "b", .down, rows: rows), "d")
        XCTAssertEqual(GridNavigation.move(from: "c", .down, rows: rows), "e")
        XCTAssertEqual(GridNavigation.move(from: "e", .up, rows: rows), "c")
        XCTAssertEqual(GridNavigation.move(from: "e", .down, rows: rows), "f")
    }

    func testEdgesAndUnknownIDsGoNowhere() {
        XCTAssertNil(GridNavigation.move(from: "a", .left, rows: rows))
        XCTAssertNil(GridNavigation.move(from: "a", .up, rows: rows))
        XCTAssertNil(GridNavigation.move(from: "f", .right, rows: rows))
        XCTAssertNil(GridNavigation.move(from: "f", .down, rows: rows))
        XCTAssertNil(GridNavigation.move(from: "zzz", .right, rows: rows))
    }
}
