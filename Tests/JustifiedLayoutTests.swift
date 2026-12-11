import XCTest
@testable import ImmichDesktop

final class JustifiedLayoutTests: XCTestCase {
    private func rowWidth(_ row: JustifiedLayout.Row, spacing: Double) -> Double {
        row.widths.reduce(0, +) + spacing * Double(row.widths.count - 1)
    }

    func testFullRowsFillTheWidthAndCoverEveryItemOnce() {
        let ratios: [Double?] = [1.5, 0.75, 1, 1.33, 1.78, 0.56, 1, 1.5, 2, 0.8, 1.2]
        let rows = JustifiedLayout.rows(aspectRatios: ratios, width: 900, targetHeight: 200, spacing: 2)
        XCTAssertEqual(rows.flatMap { Array($0.range) }, Array(ratios.indices))
        for row in rows.dropLast() {
            XCTAssertEqual(rowWidth(row, spacing: 2), 900, accuracy: 0.001)
            XCTAssertEqual(row.widths.count, row.range.count)
        }
    }

    func testRowHeightStaysNearTarget() {
        let ratios = Array(repeating: Optional(1.5), count: 40)
        let rows = JustifiedLayout.rows(aspectRatios: ratios, width: 1000, targetHeight: 235)
        for row in rows.dropLast() {
            XCTAssertEqual(row.height, 235, accuracy: 235 * 0.35)
        }
    }

    func testLastRowKeepsTargetHeightAndIsLeftAligned() {
        let rows = JustifiedLayout.rows(aspectRatios: [1, 1, 1, 1, 1], width: 1000, targetHeight: 300)
        let last = rows.last!
        XCTAssertEqual(last.height, 300)
        XCTAssertLessThan(rowWidth(last, spacing: 0), 1000)
    }

    func testSingleItemNarrowerThanTheRowIsNotStretched() {
        let rows = JustifiedLayout.rows(aspectRatios: [1], width: 800, targetHeight: 200)
        XCTAssertEqual(rows, [JustifiedLayout.Row(range: 0..<1, height: 200, widths: [200])])
    }

    func testUnknownAndInvalidRatiosAreSquares() {
        let rows = JustifiedLayout.rows(aspectRatios: [nil, 0, -2, .nan, .infinity],
                                        width: 10_000, targetHeight: 100)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].widths, [100, 100, 100, 100, 100])
    }

    func testPanoramaIsClampedAndFitsTheWidth() {
        let rows = JustifiedLayout.rows(aspectRatios: [12], width: 300, targetHeight: 200)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].widths[0], 300, accuracy: 0.001)
        XCTAssertEqual(rows[0].height, 300 / JustifiedLayout.ratioRange.upperBound, accuracy: 0.001)
    }

    func testOddRatiosStillCoverEveryItem() {
        let ratios: [Double?] = [4, 0.25, 4, 0.25, 3.9, 0.3, 1, nil, 2.5]
        let rows = JustifiedLayout.rows(aspectRatios: ratios, width: 500, targetHeight: 150, spacing: 2)
        XCTAssertEqual(rows.flatMap { Array($0.range) }, Array(ratios.indices))
        for row in rows {
            XCTAssertLessThanOrEqual(rowWidth(row, spacing: 2), 500.001)
            XCTAssertGreaterThan(row.height, 0)
        }
    }

    func testEmptyInputOrNoWidthGivesNoRows() {
        XCTAssertEqual(JustifiedLayout.rows(aspectRatios: [], width: 500, targetHeight: 200), [])
        XCTAssertEqual(JustifiedLayout.rows(aspectRatios: [1], width: 0, targetHeight: 200), [])
        XCTAssertEqual(JustifiedLayout.rows(aspectRatios: [1], width: 500, targetHeight: 0), [])
    }
}

final class TimelineGroupingTests: XCTestCase {
    private func asset(_ id: String, local: String?, created: String? = nil) -> ImmichAsset {
        ImmichAsset(id: id, type: "IMAGE", originalFileName: "\(id).jpg",
                    fileCreatedAt: created, fileModifiedAt: nil, exifInfo: nil, localDateTime: local)
    }

    func testGroupsByMonthThenDayUsingLocalDate() {
        var grouping = TimelineGrouping(currentYear: 2025)
        // 23:30 UTC on the 9th is still the 9th on the photographer's clock.
        grouping.append(asset("a", local: "2025-12-09T23:30:00.000Z", created: "2025-12-10T07:30:00.000Z"))
        grouping.append(asset("b", local: "2025-12-09T08:00:00.000Z"))
        grouping.append(asset("c", local: "2025-12-01T08:00:00.000Z"))
        grouping.append(asset("d", local: "2025-11-30T08:00:00.000Z"))

        XCTAssertEqual(grouping.months.map(\.id), ["2025-12", "2025-11"])
        XCTAssertEqual(grouping.months.map(\.title), ["December 2025", "November 2025"])
        XCTAssertEqual(grouping.months[0].days.map(\.id), ["2025-12-09", "2025-12-01"])
        XCTAssertEqual(grouping.months[0].days[0].assets.map(\.id), ["a", "b"])
        XCTAssertEqual(grouping.months[0].days[0].title, "Tue, Dec 9")
    }

    func testDayTitleNamesTheYearOutsideTheCurrentYear() {
        var grouping = TimelineGrouping(currentYear: 2025)
        grouping.append(asset("a", local: "2024-06-01T12:00:00.000Z"))
        XCTAssertEqual(grouping.months[0].days[0].title, "Sat, Jun 1, 2024")
    }

    func testFallsBackToFileCreatedAtAndUnknown() {
        var grouping = TimelineGrouping(currentYear: 2025)
        grouping.append(asset("a", local: nil, created: "2025-03-04T10:00:00.000Z"))
        grouping.append(asset("b", local: nil, created: nil))
        grouping.append(asset("c", local: "garbage"))
        XCTAssertEqual(grouping.months.map(\.id), ["2025-03", "unknown"])
        XCTAssertEqual(grouping.months[1].title, "Unknown Date")
        XCTAssertEqual(grouping.months[1].days.map(\.title), [""])
        XCTAssertEqual(grouping.months[1].days[0].assets.map(\.id), ["b", "c"])
    }

    func testRepeatedDayAfterANewerOneJoinsItsExistingGroup() {
        var grouping = TimelineGrouping(currentYear: 2025)
        grouping.append(asset("a", local: "2025-05-02T10:00:00.000Z"))
        grouping.append(asset("b", local: "2025-05-01T10:00:00.000Z"))
        grouping.append(asset("c", local: "2025-05-02T09:00:00.000Z"))
        XCTAssertEqual(grouping.months[0].days.map(\.id), ["2025-05-02", "2025-05-01"])
        XCTAssertEqual(grouping.months[0].days[0].assets.map(\.id), ["a", "c"])
    }
}
