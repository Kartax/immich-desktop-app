import CoreServices
import Foundation
import Observation

/// Owns the watched-folder list, FSEvents streams and the hand-off to `UploadBatch`.
///
/// Folders are watched non-recursively: only files directly inside a chosen folder
/// are uploaded, so a Downloads folder does not pull in every unpacked archive.
@MainActor
@Observable
final class WatchedFolderBackup {
    private(set) var folders: [WatchedFolder]
    /// Folders whose bookmark no longer resolves; the user must add them again.
    private(set) var inaccessible: Set<UUID> = []
    private(set) var lastError: String?

    private final class Sink {
        let folderID: UUID
        let root: String
        let handler: @MainActor (UUID, String, [String]) -> Void
        init(folderID: UUID, root: String, handler: @escaping @MainActor (UUID, String, [String]) -> Void) {
            self.folderID = folderID; self.root = root; self.handler = handler
        }
    }

    private struct Active {
        let url: URL
        let stream: FSEventStreamRef
        let sink: Sink
    }

    private struct QueuedFile {
        let folderID: UUID
        let url: URL
        let snapshot: FileSnapshot
    }

    @ObservationIgnored private let store: WatchedFolderStore
    @ObservationIgnored private let uploadBatch: UploadBatch
    @ObservationIgnored private var active: [UUID: Active] = [:]
    @ObservationIgnored private var tracker = StabilityTracker()
    @ObservationIgnored private var pendingFolder: [String: UUID] = [:]
    @ObservationIgnored private var queued: [QueuedFile] = []
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var pumpTask: Task<Void, Never>?
    @ObservationIgnored private var stopped = true

    init(store: WatchedFolderStore = .standard, uploadBatch: UploadBatch) {
        self.store = store
        self.uploadBatch = uploadBatch
        self.folders = store.load()
    }

    // MARK: - Lifecycle

    func start() {
        stopped = false
        for folder in folders where folder.isEnabled { activate(folder) }
    }

    /// Stops watching and prevents further batches; a running batch is left alone.
    func stop() {
        stopped = true
        for id in Array(active.keys) { deactivate(id) }
        tickTask?.cancel(); tickTask = nil
        queued = []
        fpLog.info("Watched folders stopped")
    }

    // MARK: - Editing

    func add(_ url: URL) {
        guard !folders.contains(where: { $0.path == url.path }) else { return }
        do {
            let bookmark = try url.bookmarkData(options: .withSecurityScope)
            // Only files that appear from now on are backed up, not the existing contents.
            let folder = WatchedFolder(id: UUID(), path: url.path, bookmark: bookmark,
                                       isEnabled: true, watermark: Date())
            folders.append(folder)
            lastError = nil
            persist()
            if stopped { start() } else { activate(folder) }
        } catch {
            lastError = "Could not keep access to \(url.lastPathComponent): \(error.localizedDescription)"
            fpLog.error("Watched folder bookmark failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func remove(_ id: UUID) {
        deactivate(id)
        folders.removeAll { $0.id == id }
        inaccessible.remove(id)
        queued.removeAll { $0.folderID == id }
        persist()
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].isEnabled = enabled
        if enabled {
            // Do not back up everything created while it was switched off.
            folders[index].watermark = Date()
            persist()
            if !stopped { activate(folders[index]) }
        } else {
            deactivate(id)
            queued.removeAll { $0.folderID == id }
            persist()
        }
    }

    // MARK: - Watching

    private func activate(_ folder: WatchedFolder) {
        guard active[folder.id] == nil else { return }
        var stale = false
        guard let resolved = try? URL(resolvingBookmarkData: folder.bookmark, options: .withSecurityScope,
                                      relativeTo: nil, bookmarkDataIsStale: &stale),
              resolved.startAccessingSecurityScopedResource() else {
            inaccessible.insert(folder.id)
            fpLog.error("Watched folder access lost: \(folder.displayName, privacy: .public)")
            return
        }
        inaccessible.remove(folder.id)
        if stale, let fresh = try? resolved.bookmarkData(options: .withSecurityScope),
           let index = folders.firstIndex(where: { $0.id == folder.id }) {
            folders[index].bookmark = fresh
            folders[index].path = resolved.path
            persist()
        }

        let root = resolved.resolvingSymlinksInPath().path
        let sink = Sink(folderID: folder.id, root: root) { [weak self] id, root, paths in
            self?.handleEvents(folderID: id, root: root, paths: paths)
        }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(sink).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
            guard let info else { return }
            let sink = Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            MainActor.assumeIsolated { sink.handler(sink.folderID, sink.root, paths) }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents
                                             | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(nil, callback, &context, [root] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               0.5, flags) else {
            resolved.stopAccessingSecurityScopedResource()
            fpLog.error("FSEventStreamCreate failed for \(folder.displayName, privacy: .public)")
            return
        }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        active[folder.id] = Active(url: resolved, stream: stream, sink: sink)
        fpLog.info("Watching \(folder.displayName, privacy: .public)")

        for candidate in FolderScanner.candidates(in: resolved, modifiedAfter: folder.watermark) {
            note(candidate.url.path, folderID: folder.id)
        }
    }

    private func deactivate(_ id: UUID) {
        guard let entry = active.removeValue(forKey: id) else { return }
        FSEventStreamStop(entry.stream)
        FSEventStreamInvalidate(entry.stream)
        FSEventStreamRelease(entry.stream)
        entry.url.stopAccessingSecurityScopedResource()
        for (path, folderID) in pendingFolder where folderID == id {
            tracker.forget(path); pendingFolder[path] = nil
        }
        fpLog.info("Stopped watching \(entry.url.lastPathComponent, privacy: .public)")
    }

    private func handleEvents(folderID: UUID, root: String, paths: [String]) {
        for path in paths where URL(fileURLWithPath: path).deletingLastPathComponent().path == root {
            note(path, folderID: folderID)
        }
    }

    private func note(_ path: String, folderID: UUID) {
        let url = URL(fileURLWithPath: path)
        guard MediaFileFilter.qualifies(filename: url.lastPathComponent),
              let snapshot = FileSnapshot.read(url) else {
            tracker.forget(path); pendingFolder[path] = nil
            return
        }
        pendingFolder[path] = folderID
        tracker.observe(path, snapshot: snapshot, at: Date())
        startTicking()
    }

    /// Re-stat pending files once a second so growth restarts their settle timer.
    private func startTicking() {
        guard tickTask == nil else { return }
        tickTask = Task { @MainActor [weak self] in
            while let self, !self.tracker.isEmpty, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self.tick()
            }
            self?.tickTask = nil
        }
    }

    private func tick() {
        let now = Date()
        for path in tracker.pendingPaths {
            if let snapshot = FileSnapshot.read(URL(fileURLWithPath: path)) {
                tracker.observe(path, snapshot: snapshot, at: now)
            } else {
                tracker.forget(path); pendingFolder[path] = nil
            }
        }
        for ready in tracker.takeStable(at: now) {
            guard let folderID = pendingFolder.removeValue(forKey: ready.path) else { continue }
            queued.append(QueuedFile(folderID: folderID, url: URL(fileURLWithPath: ready.path),
                                     snapshot: ready.snapshot))
        }
        if !queued.isEmpty { pump() }
    }

    // MARK: - Upload hand-off

    private func pump() {
        guard pumpTask == nil else { return }
        pumpTask = Task { @MainActor [weak self] in
            while let self, !self.stopped, !self.queued.isEmpty {
                // A gallery drop or earlier batch may be running: wait, then take everything queued.
                while self.uploadBatch.isRunning, !self.stopped {
                    try? await Task.sleep(for: .seconds(2))
                }
                if self.stopped { break }
                let files = self.queued
                self.queued = []
                self.uploadBatch.start(urls: files.map(\.url))
                await self.uploadBatch.waitForCompletion()
                if self.uploadBatch.totalCount == 0 {
                    // The batch never started (not configured or server unreachable): retry later.
                    fpLog.error("Watched folder upload could not start; retrying in 60s")
                    self.queued = files + self.queued
                    try? await Task.sleep(for: .seconds(60))
                    continue
                }
                self.finish(files)
            }
            self?.pumpTask = nil
        }
    }

    private func finish(_ files: [QueuedFile]) {
        guard !uploadBatch.wasCancelled else { return }
        for file in files { tracker.markHandled(file.url.path, snapshot: file.snapshot) }
        guard uploadBatch.failures.isEmpty else {
            fpLog.error("Watched folder batch had \(self.uploadBatch.failures.count) failures; watermark kept")
            return
        }
        var ledger = WatermarkLedger()
        for file in files { ledger.record(folderID: file.folderID, modified: file.snapshot.modified) }
        for (id, date) in ledger.newest {
            if let index = folders.firstIndex(where: { $0.id == id }), date > folders[index].watermark {
                folders[index].watermark = date
            }
        }
        persist()
        fpLog.info("Watched folder batch uploaded \(files.count) files")
    }

    private func persist() {
        do { try store.save(folders) }
        catch { fpLog.error("Saving watched folders failed: \(error.localizedDescription, privacy: .public)") }
    }
}
