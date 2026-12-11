import XCTest
@testable import ImmichDesktop

final class RecentlyAddedTests: XCTestCase {
    func testCutoffIsThirtyDaysBeforeNow() {
        let now = Date(timeIntervalSince1970: 1_765_400_000)   // 2025-12-10T20:53:20Z
        XCTAssertEqual(ImmichClient.recentlyAddedCutoff(days: 30, now: now), "2025-11-10T20:53:20.000Z")
    }
}
