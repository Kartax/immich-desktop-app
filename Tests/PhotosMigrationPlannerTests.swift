import XCTest
@testable import ImmichDesktop

final class PhotosMigrationPlannerTests: XCTestCase {
    private func asset(_ id: String, _ kind: LocalAsset.Kind = .photo, favorite: Bool = false) -> LocalAsset {
        LocalAsset(id: id, kind: kind, isFavorite: favorite)
    }

    func testRemainingSkipsMigratedAndUnsupportedKindsAndKeepsFailures() {
        let snapshot = LibrarySnapshot(assets: [asset("a"), asset("b"), asset("c", .video), asset("d", .other)], albums: [])
        var state = MigrationState()
        state.migrated["a"] = "I-a"
        state.failures["b"] = "boom"
        XCTAssertEqual(MigrationPlanner.remaining(snapshot, state: state).map(\.id), ["b", "c"])
    }

    func testBatchesPreserveOrderAndSize() {
        XCTAssertEqual(MigrationPlanner.batches([1, 2, 3, 4, 5], size: 2), [[1, 2], [3, 4], [5]])
        XCTAssertEqual(MigrationPlanner.batches([Int](), size: 2), [])
        XCTAssertEqual(MigrationPlanner.batches([1, 2], size: 0), [[1, 2]])
    }

    func testRecordClearsFailureWhenRetrySucceeds() {
        var state = MigrationState()
        MigrationPlanner.record(["a": .failure(MigrationFailure(message: "x")), "b": .success("I-b")], into: &state)
        XCTAssertEqual(state.failures, ["a": "x"])
        XCTAssertEqual(state.migrated, ["b": "I-b"])
        MigrationPlanner.record(["a": .success("I-a")], into: &state)
        XCTAssertTrue(state.failures.isEmpty)
        XCTAssertEqual(state.migrated["a"], "I-a")
    }

    func testPendingFavoritesOnlyForMigratedAndNotYetApplied() {
        let snapshot = LibrarySnapshot(assets: [asset("a", favorite: true), asset("b", favorite: true),
                                                asset("c", favorite: true), asset("d")], albums: [])
        var state = MigrationState()
        state.migrated = ["a": "I-a", "b": "I-b", "d": "I-d"]
        state.favoritesApplied = ["a"]
        let pending = MigrationPlanner.pendingFavorites(snapshot, state: state)
        XCTAssertEqual(pending.map(\.localID), ["b"])
        XCTAssertEqual(pending.map(\.immichID), ["I-b"])
    }

    func testAlbumActionsMapMigratedMembersAndSkipDoneOnes() {
        let album = LocalAlbum(id: "alb", title: "Trip", assetIDs: ["a", "b", "b", "c"])
        let snapshot = LibrarySnapshot(assets: [], albums: [album])
        var state = MigrationState()
        state.migrated = ["a": "I-a", "b": "I-b"]
        state.albumMembersAdded["alb"] = ["a"]
        let actions = MigrationPlanner.albumActions(snapshot, state: state, existing: [])
        XCTAssertEqual(actions, [AlbumAction(localAlbumID: "alb", name: "Trip", immichAlbumID: nil,
                                             localAssetIDs: ["b"], immichAssetIDs: ["I-b"])])
    }

    func testAlbumActionsReuseExistingByNameButPreferSavedMapping() {
        let snapshot = LibrarySnapshot(assets: [], albums: [
            LocalAlbum(id: "one", title: "Trip", assetIDs: ["a"]),
            LocalAlbum(id: "two", title: "Family", assetIDs: ["a"]),
        ])
        var state = MigrationState()
        state.migrated = ["a": "I-a"]
        state.albumMap["two"] = "mapped"
        let actions = MigrationPlanner.albumActions(snapshot, state: state,
                                                    existing: [(id: "e-trip", name: "Trip"), (id: "e-family", name: "Family")])
        XCTAssertEqual(actions.map(\.immichAlbumID), ["e-trip", "mapped"])
    }

    func testAlbumWithNothingMigratedYetProducesNoAction() {
        let snapshot = LibrarySnapshot(assets: [], albums: [LocalAlbum(id: "x", title: "T", assetIDs: ["a"])])
        XCTAssertTrue(MigrationPlanner.albumActions(snapshot, state: MigrationState(), existing: []).isEmpty)
    }

    func testStoreRoundTripsAndMissingFileIsEmptyState() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MigrationStore(url: dir.appendingPathComponent("nested/state.json"))
        XCTAssertEqual(store.load(), MigrationState())
        var state = MigrationState()
        state.serverBase = "https://immich.example/api"
        state.migrated = ["a": "I-a"]
        state.albumMembersAdded = ["alb": ["a"]]
        try store.save(state)
        XCTAssertEqual(store.load(), state)
    }

    func testSnapshotCounts() {
        let snapshot = LibrarySnapshot(assets: [asset("a", favorite: true), asset("b", .video), asset("c", .video, favorite: true)],
                                       albums: [])
        XCTAssertEqual(snapshot.photoCount, 1)
        XCTAssertEqual(snapshot.videoCount, 2)
        XCTAssertEqual(snapshot.favoriteCount, 2)
    }

    func testKeyPermissionRules() {
        XCTAssertTrue(ImmichClient.keyHasPermission("asset.update", in: nil))
        XCTAssertTrue(ImmichClient.keyHasPermission("asset.update", in: ["all"]))
        XCTAssertTrue(ImmichClient.keyHasPermission("asset.update", in: ["asset.update"]))
        XCTAssertFalse(ImmichClient.keyHasPermission("asset.update", in: ["asset.read"]))
    }
}
