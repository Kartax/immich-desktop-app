import XCTest
@testable import ImmichDesktop

final class ImportLedgerTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ImportLedgerTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("ledger.json")
    }

    func testKeyDistinguishesDeviceNameSizeAndDate() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let base = ImportLedger.key(deviceID: "A", name: "IMG_1.HEIC", size: 10, created: date)
        XCTAssertNotEqual(base, ImportLedger.key(deviceID: "B", name: "IMG_1.HEIC", size: 10, created: date))
        XCTAssertNotEqual(base, ImportLedger.key(deviceID: "A", name: "IMG_2.HEIC", size: 10, created: date))
        XCTAssertNotEqual(base, ImportLedger.key(deviceID: "A", name: "IMG_1.HEIC", size: 11, created: date))
        XCTAssertNotEqual(base, ImportLedger.key(deviceID: "A", name: "IMG_1.HEIC", size: 10,
                                                 created: date.addingTimeInterval(5)))
        XCTAssertNotEqual(base, ImportLedger.key(deviceID: "A", name: "IMG_1.HEIC", size: 10, created: nil))
    }

    func testKeyIgnoresSubSecondJitter() {
        XCTAssertEqual(
            ImportLedger.key(deviceID: "A", name: "x", size: 1, created: Date(timeIntervalSince1970: 1_700_000_000.2)),
            ImportLedger.key(deviceID: "A", name: "x", size: 1, created: Date(timeIntervalSince1970: 1_700_000_000.9)))
    }

    func testInsertedKeysSurviveReload() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var ledger = ImportLedger(fileURL: url)
        XCTAssertFalse(ledger.contains("k1"))
        try ledger.insert(["k1", "k2"])
        XCTAssertTrue(ledger.contains("k1"))

        let reloaded = ImportLedger(fileURL: url)
        XCTAssertTrue(reloaded.contains("k1"))
        XCTAssertTrue(reloaded.contains("k2"))
        XCTAssertFalse(reloaded.contains("k3"))
    }

    func testCorruptFileStartsEmptyAndIsReplacedOnInsert() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        var ledger = ImportLedger(fileURL: url)
        XCTAssertTrue(ledger.keys.isEmpty)
        try ledger.insert(["k"])
        XCTAssertTrue(ImportLedger(fileURL: url).contains("k"))
    }

    func testInMemoryLedgerNeverTouchesDisk() throws {
        var ledger = ImportLedger(fileURL: nil)
        try ledger.insert(["k"])
        XCTAssertTrue(ledger.contains("k"))
    }

    func testChunkerBoundsCountAndBytes() {
        let items = (0..<5).map { ImportChunker.Item(name: "f\($0)", size: 400) }
        XCTAssertEqual(ImportChunker.chunks(of: items, maxCount: 2, maxBytes: 10_000), [[0, 1], [2, 3], [4]])
        XCTAssertEqual(ImportChunker.chunks(of: items, maxCount: 40, maxBytes: 1000), [[0, 1], [2, 3], [4]])
    }

    func testChunkerKeepsOversizedFileAloneAndSeparatesDuplicateNames() {
        let items = [ImportChunker.Item(name: "big", size: 5000),
                     ImportChunker.Item(name: "a", size: 1),
                     ImportChunker.Item(name: "a", size: 2),
                     ImportChunker.Item(name: "b", size: 1)]
        XCTAssertEqual(ImportChunker.chunks(of: items, maxCount: 40, maxBytes: 1000), [[0], [1], [2, 3]])
        XCTAssertEqual(ImportChunker.chunks(of: [], maxCount: 3, maxBytes: 10), [])
    }
}
