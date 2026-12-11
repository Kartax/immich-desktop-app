import XCTest
import MapKit
@testable import ImmichDesktop

final class MapAndMemoriesTests: XCTestCase {
    private func marker(_ id: String, _ lat: Double, _ lon: Double, city: String? = nil) -> ImmichMapMarker {
        ImmichMapMarker(id: id, lat: lat, lon: lon, city: city, country: city == nil ? nil : "USA")
    }

    func testNearbyMarkersMergeAndFarOnesStayApart() {
        let region = MKCoordinateRegion(center: .init(latitude: 39.7, longitude: -105),
                                        span: .init(latitudeDelta: 8, longitudeDelta: 8))
        let markers = [marker("a", 39.70, -104.99, city: "Denver"), marker("b", 39.71, -104.98),
                       marker("c", 34.05, -118.24)]
        let clusters = MapClusters.clusters(markers, in: region)
        XCTAssertEqual(clusters.count, 2)
        XCTAssertEqual(clusters[0].ids, ["a", "b"])
        XCTAssertEqual(clusters[0].title, "Denver, USA")
        XCTAssertEqual(clusters[1].ids, ["c"])
    }

    func testOnThisDayTitleCountsYears() {
        let memory = ImmichMemory(id: "m", type: "on_this_day", memoryAt: "2023-12-10T00:00:00.000Z",
                                  data: .init(year: 2023), assets: [])
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 10))!
        XCTAssertTrue(MemoriesView.title(for: memory, now: now).hasPrefix("3 years ago"))
    }
}
