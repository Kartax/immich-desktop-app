import XCTest
@testable import ImmichDesktop

final class BulkScannerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BulkScannerTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ contents: String = "x") throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    func testKindByTypeConformance() {
        XCTAssertEqual(BulkScanner.kind(ofExtension: "JPG"), .image)
        XCTAssertEqual(BulkScanner.kind(ofExtension: "heic"), .image)
        XCTAssertEqual(BulkScanner.kind(ofExtension: "dng"), .image)
        XCTAssertEqual(BulkScanner.kind(ofExtension: "mp4"), .video)
        XCTAssertEqual(BulkScanner.kind(ofExtension: "MOV"), .video)
        XCTAssertEqual(BulkScanner.kind(ofExtension: "mkv"), .video)
        XCTAssertNil(BulkScanner.kind(ofExtension: "json"))
        XCTAssertNil(BulkScanner.kind(ofExtension: "txt"))
        XCTAssertNil(BulkScanner.kind(ofExtension: "html"))
        XCTAssertNil(BulkScanner.kind(ofExtension: ""))
    }

    func testScanRecursesAndSkipsHiddenJSONAndOtherFiles() throws {
        try write("a.jpg", "1234")
        try write("sub/deeper/b.mov", "123456")
        try write("sub/notes.txt")
        try write(".hidden.jpg")
        try write(".Trash/c.jpg")
        try write("sub/._b.mov")
        try write("sub/data.json")
        let result = try BulkScanner.scan(root: root)
        XCTAssertEqual(result.files.map(\.path), ["a.jpg", "sub/deeper/b.mov"])
        XCTAssertEqual(result.imageCount, 1)
        XCTAssertEqual(result.videoCount, 1)
        XCTAssertEqual(result.totalBytes, 10)
        XCTAssertEqual(result.withMetadataCount, 0)
        XCTAssertTrue(result.albums.isEmpty)
    }

    func testTakeoutLayoutMatchesSidecarsAndDetectsAlbums() throws {
        let photos = "Takeout/Google Photos"
        try write("\(photos)/Photos from 2020/IMG_1.jpg")
        try write("\(photos)/Photos from 2020/IMG_1.jpg.json", #"{"photoTakenTime":{"timestamp":"1560000000"}}"#)
        try write("\(photos)/Photos from 2020/IMG_2(1).jpg")
        try write("\(photos)/Photos from 2020/IMG_2.jpg(1).json", "{}")
        try write("\(photos)/Photos from 2020/metadata.json", #"{"title":"Photos from 2020"}"#)
        try write("\(photos)/Summer Trip/IMG_1.jpg")
        try write("\(photos)/Summer Trip/IMG_1.jpg.supplemental-metadata.json", "{}")
        try write("\(photos)/Summer Trip/IMG_3.mp4")
        try write("\(photos)/Summer Trip/metadata.json", #"{"title":"Summer Trip!"}"#)
        try write("\(photos)/Untitled/IMG_4.jpg")
        try write("\(photos)/Untitled/metadata.json", #"{"title":""}"#)
        try write("\(photos)/print-subscriptions.json", "{}")

        let result = try BulkScanner.scan(root: root)
        let byPath = Dictionary(uniqueKeysWithValues: result.files.map { ($0.path, $0) })
        XCTAssertEqual(result.fileCount, 5)
        XCTAssertEqual(result.withMetadataCount, 3)
        XCTAssertEqual(result.albums, ["Summer Trip!": 2])
        XCTAssertEqual(byPath["\(photos)/Photos from 2020/IMG_1.jpg"]?.sidecar, "\(photos)/Photos from 2020/IMG_1.jpg.json")
        XCTAssertEqual(byPath["\(photos)/Photos from 2020/IMG_2(1).jpg"]?.sidecar, "\(photos)/Photos from 2020/IMG_2.jpg(1).json")
        XCTAssertNil(byPath["\(photos)/Photos from 2020/IMG_1.jpg"]?.album)
        XCTAssertEqual(byPath["\(photos)/Summer Trip/IMG_1.jpg"]?.album, "Summer Trip!")
        XCTAssertEqual(byPath["\(photos)/Summer Trip/IMG_3.mp4"]?.album, "Summer Trip!")
        XCTAssertNil(byPath["\(photos)/Summer Trip/IMG_3.mp4"]?.sidecar)
        XCTAssertNil(byPath["\(photos)/Untitled/IMG_4.jpg"]?.album)
    }

    func testSubfoldersInheritTheNearestAlbum() throws {
        try write("Album/metadata.json", #"{"title":"Family"}"#)
        try write("Album/a.jpg")
        try write("Album/more/b.jpg")
        try write("Loose/c.jpg")
        let result = try BulkScanner.scan(root: root)
        let albums = Dictionary(uniqueKeysWithValues: result.files.map { ($0.path, $0.album) })
        XCTAssertEqual(albums["Album/a.jpg"], "Family")
        XCTAssertEqual(albums["Album/more/b.jpg"], "Family")
        XCTAssertNil(albums["Loose/c.jpg"] ?? nil)
    }

    func testAnalyzeFromANameListAloneAsUsedForZips() {
        let names = ["Takeout/Google Photos/Trip/a.jpg", "Takeout/Google Photos/Trip/a.jpg.json",
                     "Takeout/Google Photos/Trip/metadata.json", "Takeout/Google Photos/Photos from 2019/b.png",
                     "Takeout/Google Photos/Photos from 2019/metadata.json", "__MACOSX/Takeout/._x.jpg", "readme.html"]
        let result = BulkScanner.analyze(entries: names.map { ($0, 0) }) { $0.split(separator: "/").last.map(String.init) }
        XCTAssertEqual(result.fileCount, 2)
        XCTAssertEqual(result.withMetadataCount, 1)
        XCTAssertEqual(result.albums, ["Trip": 1])
    }

    func testScanHonorsCancellation() throws {
        for n in 0..<600 { try write("many/\(n).jpg") }
        XCTAssertThrowsError(try BulkScanner.scan(root: root, isCancelled: { true })) { XCTAssertTrue($0 is CancellationError) }
    }

    func testScanOfLargeTreeStaysFast() throws {
        for folder in 0..<20 { for n in 0..<250 { try write("f\(folder)/IMG_\(n).jpg") } }
        let started = Date()
        let result = try BulkScanner.scan(root: root)
        XCTAssertEqual(result.fileCount, 5000)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }
}

final class BulkJobStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BulkJobStoreTests-" + UUID().uuidString)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func makeJob(status: BulkImportJob.Status = .active) -> BulkImportJob {
        BulkImportJob(id: UUID(), createdAt: Date(timeIntervalSince1970: 1_700_000_000), connectionID: "c",
                      sources: [.init(kind: .zip, path: "/x/takeout-001.zip", bookmark: nil),
                                .init(kind: .folder, path: "/x/Photos", bookmark: Data([1, 2]))],
                      skipTrashed: true, status: status)
    }

    func testJobRoundTripAndOrdering() throws {
        let store = BulkJobStore(root: root)
        var active = makeJob()
        active.albumIDs = ["Trip": "album-1"]
        active.completedSources = [0]
        let finished = makeJob(status: .finished)
        try store.save(finished)
        try store.save(active)
        let loaded = store.loadJobs()
        XCTAssertEqual(loaded.map(\.id), [active.id, finished.id])
        XCTAssertEqual(loaded.first, active)
    }

    func testJournalFoldsIntoPerFileState() throws {
        let store = BulkJobStore(root: root)
        let id = UUID()
        try store.append([
            .init(k: "0|a.jpg", s: .failed, m: "HTTP 500"),
            .init(k: "0|a.jpg", s: .uploaded, a: "asset-1", e: false),
            .init(k: "0|a.jpg", s: .posted),
            .init(k: "0|b.jpg", s: .uploaded, a: "asset-2", e: true),
            .init(k: "0|c.jpg", s: .skipped, m: "Trashed"),
            .init(k: "1|d.jpg", s: .failed, m: "Rejected"),
            .init(k: "0|b.jpg", s: .warning, m: "album failed"),
        ], to: id)
        try store.append([.init(k: "0|a.jpg", s: .metadata)], to: id)
        store.closeJournal(id)

        let states = store.loadStates(for: id)
        XCTAssertEqual(states["0|a.jpg"]?.assetID, "asset-1")
        XCTAssertNil(states["0|a.jpg"]?.failure)
        XCTAssertEqual(states["0|a.jpg"]?.isSettled, true)
        XCTAssertEqual(states["0|b.jpg"]?.alreadyExisted, true)
        XCTAssertEqual(states["0|b.jpg"]?.isSettled, false)
        XCTAssertEqual(states["0|b.jpg"]?.warnings, ["album failed"])
        XCTAssertEqual(states["0|c.jpg"]?.isSettled, true)
        XCTAssertEqual(states["1|d.jpg"]?.failure, "Rejected")
        XCTAssertEqual(states["1|d.jpg"]?.isSettled, false)
    }

    func testPathsWithSpecialCharactersAndATornLastLineSurvive() throws {
        let store = BulkJobStore(root: root)
        let id = UUID()
        let path = "0|Trip \"2020\"/new\nline|pipe.jpg"
        try store.append([.init(k: path, s: .uploaded, a: "x", e: false)], to: id)
        store.closeJournal(id)
        let url = root.appendingPathComponent(id.uuidString).appendingPathComponent("journal.jsonl")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"k":"0|torn","s":"upl"#.utf8))
        try handle.close()
        let states = store.loadStates(for: id)
        XCTAssertEqual(states.keys.sorted(), [path])
    }

    func testDeleteRemovesTheJob() throws {
        let store = BulkJobStore(root: root)
        let job = makeJob()
        try store.save(job)
        try store.append([.init(k: "0|a", s: .uploaded, a: "1", e: false)], to: job.id)
        store.delete(job.id)
        XCTAssertTrue(store.loadJobs().isEmpty)
        XCTAssertTrue(store.loadStates(for: job.id).isEmpty)
    }

    func testReportListsFailuresSkipsAndWarnings() {
        let job = makeJob(status: .cancelled)
        var states: [String: BulkFileState] = [:]
        for entry in [BulkJournalEntry(k: "0|a.jpg", s: .uploaded, a: "1", e: false),
                      .init(k: "0|b.jpg", s: .uploaded, a: "2", e: true),
                      .init(k: "0|c.jpg", s: .failed, m: "HTTP 413"),
                      .init(k: "1|d/e.jpg", s: .skipped, m: "Trashed in Google Photos"),
                      .init(k: "1|d/f.jpg", s: .uploaded, a: "3", e: false),
                      .init(k: "1|d/f.jpg", s: .warning, m: "album failed")] {
            BulkJobStore.apply(entry, to: &states)
        }
        let report = BulkReport.make(job: job, states: states)
        XCTAssertTrue(report.cancelled)
        XCTAssertEqual(report.newCount, 2)
        XCTAssertEqual(report.alreadyExistedCount, 1)
        XCTAssertEqual(report.failures.map(\.file), ["takeout-001.zip > c.jpg"])
        XCTAssertEqual(report.skipped.map(\.file), ["d/e.jpg"])
        XCTAssertEqual(report.warnings.map(\.reason), ["album failed"])
        XCTAssertTrue(report.text.contains("takeout-001.zip > c.jpg: HTTP 413"))
        XCTAssertTrue(report.text.contains("Failed: 1"))
    }
}

final class ZipToolTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ZipToolTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func makeZip() throws -> URL {
        let source = root.appendingPathComponent("src/Takeout/Google Photos/Trip")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("jpeg".utf8).write(to: source.appendingPathComponent("IMG_1.jpg"))
        try Data("{}".utf8).write(to: source.appendingPathComponent("IMG_1.jpg.json"))
        try Data("é".utf8).write(to: source.appendingPathComponent("é ü.jpg"))
        let zip = root.appendingPathComponent("takeout.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = root.appendingPathComponent("src")
        process.arguments = ["-q", "-r", zip.path, "Takeout"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return zip
    }

    func testListAndExtract() async throws {
        let zip = try makeZip()
        let names = try await ZipTool.listEntries(zip: zip)
        XCTAssertTrue(names.contains("Takeout/Google Photos/Trip/IMG_1.jpg"))
        XCTAssertFalse(names.contains { $0.hasSuffix("/") })

        let destination = root.appendingPathComponent("out")
        try await ZipTool.extract(zip: zip, to: destination)
        let scan = try BulkScanner.scan(root: destination)
        XCTAssertEqual(scan.fileCount, 2)
        XCTAssertEqual(scan.withMetadataCount, 1)
    }

    func testBadZipReportsAnError() async throws {
        let bogus = root.appendingPathComponent("bogus.zip")
        try Data("not a zip".utf8).write(to: bogus)
        do {
            try await ZipTool.extract(zip: bogus, to: root.appendingPathComponent("out2"))
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("bogus.zip"))
        }
    }
}
