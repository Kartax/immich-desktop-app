import XCTest
@testable import ImmichDesktop

final class LockedFolderTests: XCTestCase {
    func testASessionTokenReplacesTheAPIKey() throws {
        let client = try XCTUnwrap(ImmichClient(serverURL: "https://photos.example", apiKey: "key"))
        XCTAssertEqual(client.request("assets").value(forHTTPHeaderField: "x-api-key"), "key")
        XCTAssertNil(client.request("assets").value(forHTTPHeaderField: "Authorization"))

        let signedIn = client.withSession("token")
        let req = signedIn.request("assets")
        XCTAssertNil(req.value(forHTTPHeaderField: "x-api-key"))
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer token")
        XCTAssertEqual(signedIn.videoPlaybackResource(id: "a").headers, ["Authorization": "Bearer token"])
        XCTAssertEqual(signedIn.connectionID, client.connectionID)
    }

    @MainActor
    func testMovingToTheLockedFolderLeavesEveryListButTrash() throws {
        let session = try XCTUnwrap(ImmichClient(serverURL: "https://photos.example", apiKey: "key"))
            .withSession("token")
        XCTAssertTrue(GalleryViewModel.removes(.moveToLocked(session: session), from: .timeline))
        XCTAssertTrue(GalleryViewModel.removes(.moveToLocked(session: session), from: .album(id: "x")))
        XCTAssertFalse(GalleryViewModel.removes(.moveToLocked(session: session), from: .trash))
    }
}
