import Foundation
import Observation

/// Keeps a security-scoped URL open for as long as this object lives.
final class ScopedAccess {
    let url: URL
    private let started: Bool
    init(_ url: URL) {
        self.url = url
        started = url.startAccessingSecurityScopedResource()
    }
    deinit { if started { url.stopAccessingSecurityScopedResource() } }
}

/// App-owned bulk import: scans folders and Google Takeout exports, uploads them in
/// chunks through the shared `UploadBatch` (so the server's checksum de-duplication
/// applies), then applies Takeout metadata and albums. Progress is journaled to disk,
/// so an interrupted import can be resumed, and it keeps running when the window closes.
@MainActor
@Observable
final class BulkImporter {
    enum Phase: Equatable { case setup, running, pausing, paused, finished }

    struct Summary: Equatable {
        var fileCount = 0
        var totalBytes: Int64 = 0
        var withMetadata = 0
        var albums: [String: Int] = [:]
        /// Zips are listed, not extracted, so album titles are approximated by folder names.
        var isEstimate = false
    }

    struct PendingSource: Identifiable {
        let id = UUID()
        let kind: BulkImportJob.Source.Kind
        let url: URL
        fileprivate let access: ScopedAccess
        let bookmark: Data?
        var scanning = true
        var scannedSoFar = 0
        var summary: Summary?
        var error: String?
    }

    private enum StopReason: Equatable { case pause, cancel, failure(String) }

    private struct PostItem {
        let key: String
        let assetID: String
        let existed: Bool
        let meta: TakeoutMetadata?
        let album: String?
    }

    private struct MetaItem {
        let key: String
        let assetID: String
        let meta: TakeoutMetadata
    }

    private enum MetaOutcome {
        case done(method: String)
        case notReady
        case failed(String)
    }

    static let chunkSize = 200
    private static let neededPermissions = ["asset.upload", "asset.read", "asset.update", "album.read",
                                            "album.create", "albumAsset.create"]

    private(set) var phase: Phase = .setup
    private(set) var sources: [PendingSource] = []
    var skipTrashed = true
    private(set) var resumableJobs: [BulkImportJob] = []
    private(set) var permissionNotice: String?

    private(set) var totalFiles = 0
    private(set) var processedFiles = 0
    private(set) var newCount = 0
    private(set) var existedCount = 0
    private(set) var failedCount = 0
    private(set) var skippedCount = 0
    private(set) var warningCount = 0
    private(set) var currentSource = ""
    private(set) var statusText = ""
    private(set) var errorMessage: String?
    private(set) var report: BulkReport?

    /// Files done, including those finished inside the chunk that is uploading now.
    var liveProcessed: Int {
        processedFiles + (phase == .running && uploadBatch.isRunning ? uploadBatch.completedCount : 0)
    }
    var liveFilename: String? { phase == .running ? uploadBatch.currentFilename : nil }
    var isActive: Bool { phase == .running || phase == .pausing }

    @ObservationIgnored private let uploadBatch: UploadBatch
    @ObservationIgnored private let store: BulkJobStore
    @ObservationIgnored private var job: BulkImportJob?
    @ObservationIgnored private var runtimeAccess: [ScopedAccess] = []
    @ObservationIgnored private var states: [String: BulkFileState] = [:]
    @ObservationIgnored private var expected: [Int: Int] = [:]
    @ObservationIgnored private var stop: StopReason?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    /// True while extracting or scanning, the only waits that cancelling the run may cut
    /// short. Follow-up requests are never cancelled, or a pause would lose them.
    @ObservationIgnored private var interruptible = false
    @ObservationIgnored private var scanTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var bulkMethod = "PUT"
    @ObservationIgnored private var singleMethod = "PATCH"
    @ObservationIgnored private var knownAlbums: [String: String]?

    init(uploadBatch: UploadBatch, store: BulkJobStore = BulkJobStore()) {
        self.uploadBatch = uploadBatch
        self.store = store
        Self.removeStaleExtractions()
        refreshResumableJobs()
    }

    // MARK: - Setup

    func refreshResumableJobs() {
        resumableJobs = store.loadJobs().filter { $0.status == .active }
    }

    func refreshPermissionNotice() {
        guard let client = ImmichClient() else { permissionNotice = nil; return }
        Task { [weak self] in
            guard let granted = await client.ownPermissions(), !granted.contains("all") else {
                self?.permissionNotice = nil
                return
            }
            let missing = Self.neededPermissions.filter { !granted.contains($0) }
            self?.permissionNotice = missing.isEmpty ? nil
                : "The API key lacks: \(missing.joined(separator: ", ")). Without them, uploads, metadata or albums will fail."
        }
    }

    func addFolders(_ urls: [URL]) { add(urls, kind: .folder) }
    func addZips(_ urls: [URL]) { add(urls, kind: .zip) }

    private func add(_ urls: [URL], kind: BulkImportJob.Source.Kind) {
        guard phase == .setup else { return }
        for url in urls where !sources.contains(where: { $0.url.path == url.path }) {
            let access = ScopedAccess(url)
            let bookmark = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil,
                                                 relativeTo: nil)
            let source = PendingSource(kind: kind, url: url, access: access, bookmark: bookmark)
            sources.append(source)
            scanTasks[source.id] = Task { await self.preview(source) }
        }
    }

    func removeSource(_ id: UUID) {
        guard phase == .setup else { return }
        scanTasks[id]?.cancel()
        scanTasks[id] = nil
        sources.removeAll { $0.id == id }
    }

    /// Everything added so far, as the pre-import summary.
    var previewTotals: Summary {
        var total = Summary()
        for source in sources {
            guard let summary = source.summary else { continue }
            total.fileCount += summary.fileCount
            total.totalBytes += summary.totalBytes
            total.withMetadata += summary.withMetadata
            total.isEstimate = total.isEstimate || summary.isEstimate
            total.albums.merge(summary.albums, uniquingKeysWith: +)
        }
        return total
    }

    var isScanning: Bool { sources.contains { $0.scanning } }
    var canStart: Bool {
        phase == .setup && !isScanning && sources.contains { $0.summary?.fileCount ?? 0 > 0 }
            && AppConfig.isConfigured
    }

    private func preview(_ source: PendingSource) async {
        let id = source.id
        func update(_ change: (inout PendingSource) -> Void) {
            guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
            change(&sources[index])
        }
        do {
            let summary: Summary
            switch source.kind {
            case .folder:
                let url = source.url
                let task = Task.detached(priority: .utility) { () throws -> ScanResult in
                    try BulkScanner.scan(root: url, isCancelled: { Task.isCancelled }, progress: { count in
                        Task { @MainActor in update { $0.scannedSoFar = count } }
                    })
                }
                let scan = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                summary = Summary(fileCount: scan.fileCount, totalBytes: scan.totalBytes,
                                  withMetadata: scan.withMetadataCount, albums: scan.albums)
            case .zip:
                let names = try await ZipTool.listEntries(zip: source.url)
                let scan = BulkScanner.analyze(entries: names.map { ($0, 0) }) { folder in
                    folder.split(separator: "/").last.map(String.init)
                }
                let size = Int64((try? source.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                summary = Summary(fileCount: scan.fileCount, totalBytes: size, withMetadata: scan.withMetadataCount,
                                  albums: scan.albums, isEstimate: true)
            }
            update { $0.summary = summary; $0.scanning = false }
        } catch is CancellationError {
            return
        } catch {
            update { $0.error = error.localizedDescription; $0.scanning = false }
        }
        scanTasks[id] = nil
    }

    // MARK: - Starting, pausing, resuming

    func startImport() {
        guard canStart, let client = ImmichClient() else { return }
        let included = sources.filter { ($0.summary?.fileCount ?? 0) > 0 }
        let job = BulkImportJob(id: UUID(), createdAt: Date(), connectionID: client.connectionID,
                                sources: included.map { .init(kind: $0.kind, path: $0.url.path, bookmark: $0.bookmark) },
                                skipTrashed: skipTrashed)
        do { try store.save(job) } catch {
            errorMessage = "Could not save the import job: \(error.localizedDescription)"
            return
        }
        for (index, source) in included.enumerated() { expected[index] = source.summary?.fileCount ?? 0 }
        runtimeAccess = included.map(\.access)
        sources = []
        scanTasks.values.forEach { $0.cancel() }
        scanTasks = [:]
        begin(job: job)
    }

    func resume(job: BulkImportJob) {
        guard phase == .setup || phase == .paused else { return }
        var access: [ScopedAccess] = []
        for source in job.sources {
            var url = URL(fileURLWithPath: source.path)
            var stale = false
            if let bookmark = source.bookmark,
               let resolved = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                                       relativeTo: nil, bookmarkDataIsStale: &stale) {
                url = resolved
            }
            let scoped = ScopedAccess(url)
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                errorMessage = "\(source.name) is no longer accessible. Discard this import, or restore the file and try again."
                return
            }
            access.append(scoped)
        }
        runtimeAccess = access
        expected = [:]
        begin(job: job)
    }

    /// Continues a paused import in this session.
    func resume() {
        guard phase == .paused, let job else { return }
        begin(job: job)
    }

    func pause() {
        guard phase == .running else { return }
        requestStop(.pause)
    }

    func cancel() {
        guard isActive || phase == .paused else { return }
        if phase == .paused { Task { await self.finishRun(stop: .cancel) } } else { requestStop(.cancel) }
    }

    /// Used when quitting: stop at a safe point and wait until the journal is closed.
    func pauseAndWait() async {
        if phase == .running { requestStop(.pause) }
        await runTask?.value
    }

    func discard(job: BulkImportJob) {
        store.delete(job.id)
        refreshResumableJobs()
    }

    /// Back to an empty setup screen after a finished or discarded import.
    func reset() {
        guard phase == .finished || phase == .setup || phase == .paused else { return }
        if phase == .paused, let job { store.closeJournal(job.id) }
        job = nil
        states = [:]
        runtimeAccess = []
        report = nil
        errorMessage = nil
        statusText = ""
        totalFiles = 0; processedFiles = 0; newCount = 0; existedCount = 0
        failedCount = 0; skippedCount = 0; warningCount = 0
        phase = .setup
        refreshResumableJobs()
    }

    private func requestStop(_ reason: StopReason) {
        if stop == nil || reason == .cancel { stop = reason }
        phase = .pausing
        statusText = reason == .cancel ? "Cancelling…" : "Pausing after the current file…"
        uploadBatch.cancel()
        if interruptible { runTask?.cancel() }
    }

    private func begin(job: BulkImportJob) {
        self.job = job
        states = store.loadStates(for: job.id)
        for (index, _) in job.sources.enumerated() where job.completedSources.contains(index) && expected[index] == nil {
            expected[index] = states.keys.filter { $0.hasPrefix("\(index)|") }.count
        }
        stop = nil
        errorMessage = nil
        report = nil
        knownAlbums = nil
        phase = .running
        recount()
        runTask = Task { await self.run() }
    }

    // MARK: - The run

    private func run() async {
        do {
            for index in job!.sources.indices where !job!.completedSources.contains(index) {
                if stop != nil { break }
                try await processSource(index)
                if stop == nil {
                    job!.completedSources.append(index)
                    try? store.save(job!)
                }
            }
        } catch is CancellationError {
            if stop == nil { stop = .pause }
        } catch {
            fpLog.error("Bulk import stopped: \(error.localizedDescription, privacy: .public)")
            if stop == nil { stop = .failure(error.localizedDescription) }
        }
        await finishRun(stop: stop)
    }

    private func finishRun(stop reason: StopReason?) async {
        guard var job else { return }
        store.closeJournal(job.id)
        Self.removeStaleExtractions()
        recount()
        switch reason {
        case nil:
            job.status = .finished
        case .cancel:
            job.status = .cancelled
        case .pause, .failure:
            if case .failure(let message) = reason { errorMessage = message }
            phase = .paused
            statusText = "Paused"
            runTask = nil
            stop = nil
            self.job = job
            return
        }
        self.job = job
        try? store.save(job)
        report = BulkReport.make(job: job, states: states)
        phase = .finished
        statusText = job.status == .cancelled ? "Cancelled" : "Finished"
        runtimeAccess = []
        runTask = nil
        stop = nil
        refreshResumableJobs()
    }

    private func currentClient() throws -> ImmichClient {
        guard let client = ImmichClient() else { throw URLError(.userAuthenticationRequired) }
        guard client.connectionID == job?.connectionID else {
            throw BulkImportError.connectionChanged
        }
        return client
    }

    private func key(_ index: Int, _ path: String) -> String { "\(index)|\(path)" }

    private func processSource(_ index: Int) async throws {
        guard let job else { return }
        let source = job.sources[index]
        let sourceURL = runtimeAccess[index].url
        currentSource = source.name

        var root = sourceURL
        var extraction: URL?
        if source.kind == .zip {
            statusText = "Extracting \(source.name)…"
            let folder = Self.extractionRoot(job.id).appendingPathComponent("zip-\(index)", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            extraction = folder
            interruptible = true
            defer { interruptible = false }
            do { try await ZipTool.extract(zip: sourceURL, to: folder) } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
            root = folder
        }
        defer { if let extraction { try? FileManager.default.removeItem(at: extraction) } }

        statusText = "Scanning \(source.name)…"
        interruptible = true
        defer { interruptible = false }
        let scanRoot = root
        let scanner = Task.detached(priority: .utility) {
            try BulkScanner.scan(root: scanRoot, isCancelled: { Task.isCancelled })
        }
        let scan = try await withTaskCancellationHandler { try await scanner.value } onCancel: { scanner.cancel() }
        interruptible = false
        expected[index] = scan.fileCount
        recount()

        let unsettled = scan.files.filter { !(states[key(index, $0.path)]?.isSettled ?? false) }
        var metaQueue: [MetaItem] = []
        var offset = 0
        while offset < unsettled.count, stop == nil {
            let chunk = Array(unsettled[offset..<min(offset + Self.chunkSize, unsettled.count)])
            offset += chunk.count
            try await processChunk(chunk, index: index, root: root, metaQueue: &metaQueue)
        }
        if stop == nil { try await applyMetadata(metaQueue) }
        recount()
    }

    private func recount() {
        var attempted = 0, new = 0, existed = 0, failed = 0, skipped = 0, warnings = 0
        for state in states.values {
            if state.uploaded {
                attempted += 1
                if state.alreadyExisted { existed += 1 } else { new += 1 }
            } else if state.failure != nil {
                attempted += 1; failed += 1
            } else if state.skipReason != nil {
                attempted += 1
            }
            if state.skipReason != nil { skipped += 1 }
            warnings += state.warnings.count
        }
        processedFiles = attempted
        newCount = new; existedCount = existed; failedCount = failed
        skippedCount = skipped; warningCount = warnings
        totalFiles = max(expected.values.reduce(0, +), attempted)
    }

    private func record(_ entries: [BulkJournalEntry]) throws {
        guard let job, !entries.isEmpty else { return }
        try store.append(entries, to: job.id)
        for entry in entries { BulkJobStore.apply(entry, to: &states) }
    }

    // MARK: - One chunk

    private func processChunk(_ chunk: [ScannedFile], index: Int, root: URL,
                              metaQueue: inout [MetaItem]) async throws {
        let client = try currentClient()
        statusText = "Reading metadata…"
        let metas: [TakeoutMetadata?] = await Task.detached(priority: .utility) {
            chunk.map { file in file.sidecar.flatMap { BulkScanner.readMetadata(root: root, sidecar: $0) } }
        }.value

        var entries: [BulkJournalEntry] = []
        var toUpload: [Int] = []
        for (i, file) in chunk.enumerated() {
            let k = key(index, file.path)
            if job!.skipTrashed, metas[i]?.trashed == true {
                entries.append(.init(k: k, s: .skipped, m: "Trashed in Google Photos"))
            } else if states[k]?.uploaded != true {
                toUpload.append(i)
            }
        }

        if !toUpload.isEmpty {
            statusText = "Uploading from \(currentSource)"
            let urls = toUpload.map { root.appendingPathComponent(chunk[$0].path) }
            var fallbacks: [String: Date] = [:]
            for (n, i) in toUpload.enumerated() { if let date = metas[i]?.takenAt { fallbacks[urls[n].path] = date } }
            uploadBatch.start(urls: urls, dateFallbacks: fallbacks)
            await uploadBatch.waitForCompletion()

            let startFailure = uploadBatch.failures.first { $0.sourcePath == nil }?.message
            let interrupted = uploadBatch.wasCancelled
            var failureByPath: [String: String] = [:]
            for failure in uploadBatch.failures { if let path = failure.sourcePath { failureByPath[path] = failure.message } }
            if let startFailure, uploadBatch.uploadedBySource.isEmpty, failureByPath.isEmpty {
                stop = stop ?? .failure(startFailure)
            } else if interrupted, stop == nil {
                stop = .failure("Uploads were stopped from the menu bar. Resume to continue.")
            }
            for (n, i) in toUpload.enumerated() {
                let k = key(index, chunk[i].path)
                if let up = uploadBatch.uploadedBySource[urls[n].path] {
                    entries.append(.init(k: k, s: .uploaded, a: up.asset.id, e: up.alreadyExisted))
                } else if let reason = failureByPath[urls[n].path] {
                    entries.append(.init(k: k, s: .failed, m: reason))
                } else if !interrupted, stop == nil {
                    entries.append(.init(k: k, s: .failed, m: "The upload did not complete."))
                }
            }
            uploadBatch.dismissResult()
        }
        try record(entries)
        recount()

        // Follow-up for everything uploaded, including files uploaded before a pause.
        var posts: [PostItem] = []
        for (i, file) in chunk.enumerated() {
            let k = key(index, file.path)
            guard let state = states[k], state.uploaded, let assetID = state.assetID else { continue }
            if !state.posted {
                posts.append(PostItem(key: k, assetID: assetID, existed: state.alreadyExisted, meta: metas[i], album: file.album))
            }
            if !state.alreadyExisted, !state.metadataDone, let meta = metas[i], meta.hasPatchableFields {
                metaQueue.append(MetaItem(key: k, assetID: assetID, meta: meta))
            }
        }
        try await applyPosts(posts, client: client)
        recount()
    }

    // MARK: - Favorites, archive, albums

    private func applyPosts(_ items: [PostItem], client: ImmichClient) async throws {
        guard !items.isEmpty else { return }
        statusText = "Applying favorites and albums…"
        var warnings: [BulkJournalEntry] = []
        func warn(_ keys: [String], _ what: String, _ error: Error) {
            fpLog.error("Bulk import \(what, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            warnings += keys.map { .init(k: $0, s: .warning, m: "\(what): \(error.localizedDescription)") }
        }

        // Only assets this import created are changed: an asset already on the server
        // keeps whatever favorite/archive state its owner gave it.
        let fresh = items.filter { !$0.existed }
        for (title, fields, selected) in [
            ("Marking favorites", ["isFavorite": true as Any], fresh.filter { $0.meta?.favorited == true }),
            ("Archiving", ["visibility": "archive" as Any], fresh.filter { $0.meta?.archived == true }),
        ] where !selected.isEmpty {
            do {
                bulkMethod = try await retrying {
                    try await client.bulkUpdateAssets(ids: selected.map(\.assetID), fields: fields,
                                                      preferredMethod: self.bulkMethod)
                }
            } catch { warn(selected.map(\.key), title, error) }
        }

        var byAlbum: [String: [PostItem]] = [:]
        for item in items { if let album = item.album { byAlbum[album, default: []].append(item) } }
        for (title, members) in byAlbum.sorted(by: { $0.key < $1.key }) {
            do { try await addToAlbum(title: title, assetIDs: members.map(\.assetID), client: client) }
            catch { warn(members.map(\.key), "Adding to album \"\(title)\"", error) }
        }

        try record(warnings + items.map { .init(k: $0.key, s: .posted) })
    }

    private func addToAlbum(title: String, assetIDs: [String], client: ImmichClient) async throws {
        if let id = job?.albumIDs[title] {
            try await retrying { try await client.addAssets(ids: assetIDs, toAlbum: id) }
            return
        }
        if knownAlbums == nil {
            knownAlbums = [:]
            for album in (try? await client.albums()) ?? [] where knownAlbums?[album.albumName] == nil {
                knownAlbums?[album.albumName] = album.id
            }
        }
        if let existing = knownAlbums?[title] {
            try await retrying { try await client.addAssets(ids: assetIDs, toAlbum: existing) }
            job?.albumIDs[title] = existing
        } else {
            let album = try await retrying { try await client.createAlbum(name: title, assetIDs: assetIDs) }
            knownAlbums?[title] = album.id
            job?.albumIDs[title] = album.id
        }
        if let job { try? store.save(job) }
    }

    // MARK: - Location, date and description

    /// Immich extracts EXIF asynchronously, so metadata that Takeout knows and the
    /// file lacked can only be judged once extraction finished. Candidates that are
    /// not ready are retried a few times, then reported.
    private func applyMetadata(_ queue: [MetaItem]) async throws {
        guard !queue.isEmpty else { return }
        statusText = "Applying location and dates…"
        let client = try currentClient()
        var remaining = queue
        for round in 0..<4 where !remaining.isEmpty {
            if round > 0 { try await Task.sleep(for: .seconds(4)) }
            if stop != nil { return }
            var notReady: [MetaItem] = []
            let method = singleMethod
            var index = 0
            while index < remaining.count {
                if stop != nil { return }
                let window = Array(remaining[index..<min(index + 6, remaining.count)])
                index += window.count
                let outcomes = await withTaskGroup(of: (MetaItem, MetaOutcome).self) { group in
                    for item in window { group.addTask { (item, await Self.patchMetadata(item, client: client, method: method)) } }
                    var results: [(MetaItem, MetaOutcome)] = []
                    for await result in group { results.append(result) }
                    return results
                }
                var entries: [BulkJournalEntry] = []
                for (item, outcome) in outcomes {
                    switch outcome {
                    case .done(let used):
                        singleMethod = used
                        entries.append(.init(k: item.key, s: .metadata))
                    case .notReady:
                        notReady.append(item)
                    case .failed(let message):
                        entries.append(.init(k: item.key, s: .warning, m: message))
                        entries.append(.init(k: item.key, s: .metadata))
                    }
                }
                try record(entries)
                recount()
            }
            remaining = notReady
        }
        guard stop == nil else { return }
        try record(remaining.map {
            .init(k: $0.key, s: .warning,
                  m: "The server had not extracted this file's metadata in time, so location and date from Takeout were not applied.")
        })
    }

    private nonisolated static func patchMetadata(_ item: MetaItem, client: ImmichClient,
                                                  method: String) async -> MetaOutcome {
        do {
            guard let exif = try await client.exif(ofAsset: item.assetID) else { return .notReady }
            var fields: [String: Any] = [:]
            if let lat = item.meta.latitude, let lon = item.meta.longitude,
               exif.latitude == nil || exif.longitude == nil {
                fields["latitude"] = lat
                fields["longitude"] = lon
            }
            if let taken = item.meta.takenAt, exif.dateTimeOriginal == nil {
                fields["dateTimeOriginal"] = ISO8601DateFormatter().string(from: taken)
            }
            if let text = item.meta.description, exif.description == nil { fields["description"] = text }
            guard !fields.isEmpty else { return .done(method: method) }
            return .done(method: try await client.updateAsset(id: item.assetID, fields: fields, preferredMethod: method))
        } catch {
            return .failed("Location/date/description: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func retrying<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do { return try await operation() } catch {
                attempt += 1
                guard attempt < 3, !(error is CancellationError), ImmichClient.isTransientUploadError(error) else { throw error }
                try await Task.sleep(for: .seconds(attempt))
            }
        }
    }

    private static func extractionRoot(_ id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ImmichDesktop-bulk-\(id.uuidString)", isDirectory: true)
    }

    /// Extractions are deleted right after use; this only catches ones a crash left behind.
    private static func removeStaleExtractions() {
        let temp = FileManager.default.temporaryDirectory
        for url in (try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? []
        where url.lastPathComponent.hasPrefix("ImmichDesktop-bulk-") {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

enum BulkImportError: Error, LocalizedError {
    case connectionChanged
    var errorDescription: String? {
        switch self {
        case .connectionChanged: return "The server or API key changed since this import started. Restore the original connection in Settings to resume."
        }
    }
}
