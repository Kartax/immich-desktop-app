import XCTest
@testable import ImmichDesktop

final class WatchedFoldersTests: XCTestCase {
    func testMediaFilterAcceptsImagesAndVideosOnly() {
        for name in ["a.jpg", "b.PNG", "c.heic", "d.mov", "e.mp4"] {
            XCTAssertTrue(MediaFileFilter.qualifies(filename: name), name)
        }
        for name in ["a.txt", "b.pdf", "c.mp3", "d.crdownload", "noextension", ".hidden.jpg"] {
            XCTAssertFalse(MediaFileFilter.qualifies(filename: name), name)
        }
    }

    func testTrackerReleasesOnlyAfterSettling() {
        var tracker = StabilityTracker(settle: 2)
        let t0 = Date(timeIntervalSince1970: 1000)
        let small = FileSnapshot(size: 10, modified: t0)
        tracker.observe("/x/a.jpg", snapshot: small, at: t0)
        XCTAssertTrue(tracker.takeStable(at: t0.addingTimeInterval(1)).isEmpty)

        // Growth restarts the timer.
        let grown = FileSnapshot(size: 20, modified: t0.addingTimeInterval(1.5))
        tracker.observe("/x/a.jpg", snapshot: grown, at: t0.addingTimeInterval(1.5))
        XCTAssertTrue(tracker.takeStable(at: t0.addingTimeInterval(3)).isEmpty)

        let ready = tracker.takeStable(at: t0.addingTimeInterval(3.6))
        XCTAssertEqual(ready.map(\.path), ["/x/a.jpg"])
        XCTAssertEqual(ready.first?.snapshot, grown)
        XCTAssertTrue(tracker.isEmpty)
    }

    func testRepeatedUnchangedObservationDoesNotResetTimer() {
        var tracker = StabilityTracker(settle: 2)
        let t0 = Date(timeIntervalSince1970: 1000)
        let snapshot = FileSnapshot(size: 10, modified: t0)
        tracker.observe("/x/a.jpg", snapshot: snapshot, at: t0)
        tracker.observe("/x/a.jpg", snapshot: snapshot, at: t0.addingTimeInterval(1.9))
        XCTAssertEqual(tracker.takeStable(at: t0.addingTimeInterval(2)).count, 1)
    }

    func testHandledFileIsIgnoredUntilItChanges() {
        var tracker = StabilityTracker(settle: 0)
        let t0 = Date(timeIntervalSince1970: 1000)
        let snapshot = FileSnapshot(size: 10, modified: t0)
        tracker.markHandled("/x/a.jpg", snapshot: snapshot)
        tracker.observe("/x/a.jpg", snapshot: snapshot, at: t0)
        XCTAssertTrue(tracker.isEmpty)
        tracker.observe("/x/a.jpg", snapshot: FileSnapshot(size: 11, modified: t0), at: t0)
        XCTAssertFalse(tracker.isEmpty)
    }

    func testForgetDropsPendingFile() {
        var tracker = StabilityTracker(settle: 0)
        let t0 = Date()
        tracker.observe("/x/a.jpg", snapshot: FileSnapshot(size: 1, modified: t0), at: t0)
        tracker.forget("/x/a.jpg")
        XCTAssertTrue(tracker.takeStable(at: t0).isEmpty)
    }

    func testWatermarkLedgerKeepsNewestPerFolder() {
        var ledger = WatermarkLedger()
        let a = UUID(), b = UUID()
        ledger.record(folderID: a, modified: Date(timeIntervalSince1970: 5))
        ledger.record(folderID: a, modified: Date(timeIntervalSince1970: 9))
        ledger.record(folderID: a, modified: Date(timeIntervalSince1970: 7))
        ledger.record(folderID: b, modified: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(ledger.newest[a], Date(timeIntervalSince1970: 9))
        XCTAssertEqual(ledger.newest[b], Date(timeIntervalSince1970: 1))
    }

    func testScannerFiltersByWatermarkTypeHiddenAndSubfolders() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("WatchedFoldersTests-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func make(_ path: String, age: TimeInterval) throws {
            let url = root.appendingPathComponent(path)
            try Data("x".utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        try make("new.jpg", age: 10)
        try make("old.jpg", age: 1000)
        try make("notes.txt", age: 10)
        try make(".hidden.jpg", age: 10)
        try make("sub/nested.jpg", age: 10)

        let found = FolderScanner.candidates(in: root, modifiedAfter: Date().addingTimeInterval(-100))
        XCTAssertEqual(found.map(\.url.lastPathComponent), ["new.jpg"])
    }

    func testStoreRoundTripAndMissingFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchedFoldersTests-\(UUID().uuidString)/folders.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = WatchedFolderStore(fileURL: url)
        XCTAssertEqual(store.load(), [])
        let folder = WatchedFolder(id: UUID(), path: "/Users/x/Desktop", bookmark: Data([1, 2]),
                                   isEnabled: true, watermark: Date(timeIntervalSince1970: 42))
        try store.save([folder])
        XCTAssertEqual(store.load(), [folder])
    }
}
