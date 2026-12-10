import Foundation
import Observation
import Photos

/// One-time, resumable move of the Apple Photos library into Immich. Owned by
/// AppDelegate so it keeps running when its window closes.
@MainActor
@Observable
final class PhotosMigration {
    enum Phase: Equatable { case idle, loading, ready, running, finalizing, finished }

    static let batchSize = 25

    private(set) var phase: Phase = .idle
    private(set) var authorization: PHAuthorizationStatus = PhotoLibrary.authorization
    private(set) var snapshot: LibrarySnapshot?
    private(set) var migratedCount = 0
    private(set) var totalCount = 0
    private(set) var currentName: String?
    private(set) var failures: [(id: String, message: String)] = []
    private(set) var notices: [String] = []
    private(set) var errorMessage: String?
    private(set) var pauseRequested = false
    private(set) var permissions: Set<String>?
    private(set) var permissionsChecked = false

    private var state = MigrationState()
    private let store: MigrationStore
    private let uploadBatch: UploadBatch
    private var task: Task<Void, Never>?

    init(uploadBatch: UploadBatch, store: MigrationStore = .default) {
        self.uploadBatch = uploadBatch
        self.store = store
    }

    var isBusy: Bool { phase == .running || phase == .finalizing }
    var fractionCompleted: Double { totalCount == 0 ? 0 : Double(migratedCount) / Double(totalCount) }
    var hasProgress: Bool { migratedCount > 0 }

    var isAuthorized: Bool { authorization == .authorized || authorization == .limited }

    func has(_ permission: String) -> Bool { ImmichClient.keyHasPermission(permission, in: permissions) }
    var canUpload: Bool { has("asset.upload") }
    var canSetFavorites: Bool { has("asset.update") }
    var canCreateAlbums: Bool { has("album.read") && has("album.create") && has("albumAsset.create") }

    var missingPermissionNotes: [String] {
        var notes: [String] = []
        if !canUpload { notes.append("The API key lacks asset.upload, so nothing can be moved.") }
        if !canSetFavorites { notes.append("The API key lacks asset.update: favorites will not be carried over.") }
        if !canCreateAlbums {
            notes.append("The API key lacks album.read, album.create or albumAsset.create: albums will not be recreated.")
        }
        return notes
    }

    // MARK: - Loading

    func requestAccess() async {
        authorization = await PhotoLibrary.requestAuthorization()
        if isAuthorized { await load() }
    }

    /// Reads the Photos library and the saved progress; never exports or uploads anything.
    func load() async {
        guard !isBusy, phase != .loading else { return }
        authorization = PhotoLibrary.authorization
        errorMessage = nil
        guard isAuthorized else { phase = .idle; return }
        guard let client = ImmichClient() else {
            errorMessage = "Set up the Immich server and API key in Settings first."
            phase = .idle
            return
        }
        phase = .loading
        permissions = await client.keyPermissions()
        permissionsChecked = true

        let loaded = store.load()
        let base = client.baseURL.absoluteString
        if loaded.serverBase != nil, loaded.serverBase != base {
            fpLog.info("PhotosMigration: server changed, discarding saved progress")
            state = MigrationState()
        } else {
            state = loaded
        }
        state.serverBase = base

        let snap = await Task.detached(priority: .userInitiated) { PhotoLibrary.snapshot() }.value
        snapshot = snap
        refreshCounts()
        phase = .ready
        fpLog.info("PhotosMigration: loaded \(snap.assets.count, privacy: .public) assets, \(snap.albums.count, privacy: .public) albums, \(self.migratedCount, privacy: .public) already moved")
    }

    // MARK: - Control

    func start() {
        guard phase == .ready, task == nil, let snapshot, canUpload else { return }
        guard !uploadBatch.isRunning else {
            errorMessage = "Another upload is running. Wait for it to finish, then continue."
            return
        }
        errorMessage = nil
        pauseRequested = false
        phase = .running
        task = Task { await self.run(snapshot) }
    }

    func pause() {
        guard isBusy else { return }
        pauseRequested = true
        if phase == .running, uploadBatch.isRunning { uploadBatch.cancel() }
    }

    func waitForCompletion() async { await task?.value }

    // MARK: - Run

    private func run(_ snapshot: LibrarySnapshot) async {
        defer { task = nil }
        guard let client = ImmichClient() else {
            errorMessage = "The Immich connection is no longer configured."
            phase = .ready
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotosMigration", isDirectory: true)
        try? FileManager.default.removeItem(at: root)   // leftovers from an interrupted run
        defer { try? FileManager.default.removeItem(at: root) }

        let todo = MigrationPlanner.remaining(snapshot, state: state)
        fpLog.info("PhotosMigration: \(todo.count, privacy: .public) assets to move")
        for chunk in MigrationPlanner.batches(todo, size: Self.batchSize) {
            if pauseRequested { break }
            await process(chunk, in: root.appendingPathComponent(UUID().uuidString, isDirectory: true))
        }
        currentName = nil
        if !pauseRequested {
            phase = .finalizing
            await finalize(snapshot, client: client)
        }
        phase = pauseRequested ? .ready : .finished
        pauseRequested = false
        fpLog.info("PhotosMigration: stopped in phase \(String(describing: self.phase), privacy: .public)")
    }

    private func process(_ chunk: [LocalAsset], in directory: URL) async {
        defer { try? FileManager.default.removeItem(at: directory) }
        var results: [String: Result<String, MigrationFailure>] = [:]
        var exported: [(asset: LocalAsset, files: [PhotoLibrary.ExportedFile])] = []

        for (index, asset) in chunk.enumerated() {
            if pauseRequested { break }
            currentName = "Exporting item \(migratedCount + index + 1) of \(totalCount)"
            do {
                let files = try await PhotoLibrary.export(localID: asset.id,
                                                          into: directory.appendingPathComponent(String(index), isDirectory: true))
                exported.append((asset, files))
            } catch {
                fpLog.error("PhotosMigration: export failed: \(error.localizedDescription, privacy: .public)")
                results[asset.id] = .failure(MigrationFailure(message: "Photos item could not be exported: \(error.localizedDescription)"))
            }
        }

        let urls = exported.flatMap { $0.files.map(\.url) }
        var uploaded: [URL: ImmichAsset] = [:]
        var uploadErrors: [String: String] = [:]
        if !urls.isEmpty {
            uploadBatch.start(urls: urls)
            if uploadBatch.isRunning {
                await uploadBatch.waitForCompletion()
            }
            uploaded = uploadBatch.uploadedAssetsByURL
            for failure in uploadBatch.failures { uploadErrors[failure.filename] = failure.message }
        }

        for (asset, files) in exported {
            let missing = files.filter { uploaded[$0.url] == nil }
            if missing.isEmpty, let primary = files.first, let immich = uploaded[primary.url] {
                results[asset.id] = .success(immich.id)
            } else if pauseRequested && uploadErrors.isEmpty {
                continue   // never attempted or cancelled: retried on resume, not a failure
            } else {
                let reason = missing.compactMap { uploadErrors[$0.url.lastPathComponent] }.first
                    ?? "Upload did not complete."
                let name = (missing.first ?? files.first)?.url.lastPathComponent ?? "Item"
                results[asset.id] = .failure(MigrationFailure(message: "\(name): \(reason)"))
            }
        }

        MigrationPlanner.record(results, into: &state)
        persist()
        refreshCounts()
    }

    private func finalize(_ snapshot: LibrarySnapshot, client: ImmichClient) async {
        notices = []
        if canSetFavorites {
            let pending = MigrationPlanner.pendingFavorites(snapshot, state: state)
            for chunk in MigrationPlanner.batches(pending, size: 500) {
                do {
                    try await client.updateAssets(ids: chunk.map(\.immichID), isFavorite: true)
                    state.favoritesApplied.formUnion(chunk.map(\.localID))
                    persist()
                } catch {
                    notices.append("Favorites could not be set: \(error.localizedDescription)")
                    break
                }
            }
        } else if snapshot.favoriteCount > 0 {
            notices.append("Favorites were skipped: the API key lacks asset.update.")
        }

        guard canCreateAlbums else {
            if !snapshot.albums.isEmpty {
                notices.append("Albums were skipped: the API key needs album.read, album.create and albumAsset.create.")
            }
            return
        }
        do {
            let existing = try await client.albums()
            var byName: [String: String] = [:]
            for album in existing where byName[album.albumName] == nil { byName[album.albumName] = album.id }
            let actions = MigrationPlanner.albumActions(snapshot, state: state,
                                                        existing: existing.map { ($0.id, $0.albumName) })
            for action in actions {
                if pauseRequested { return }
                do {
                    var albumID = action.immichAlbumID ?? byName[action.name]
                    if albumID == nil {
                        albumID = try await client.createAlbum(name: action.name).id
                    }
                    guard let albumID else { continue }
                    byName[action.name] = albumID
                    state.albumMap[action.localAlbumID] = albumID
                    for pair in MigrationPlanner.batches(Array(zip(action.localAssetIDs, action.immichAssetIDs)), size: 500) {
                        try await client.addAssets(pair.map(\.1), toAlbum: albumID)
                        state.albumMembersAdded[action.localAlbumID, default: []].formUnion(pair.map(\.0))
                        persist()
                    }
                    state.albumFailures[action.localAlbumID] = nil
                } catch {
                    state.albumFailures[action.localAlbumID] = error.localizedDescription
                    notices.append("Album \"\(action.name)\": \(error.localizedDescription)")
                }
                persist()
            }
        } catch {
            notices.append("Albums could not be read from Immich: \(error.localizedDescription)")
        }
    }

    private func refreshCounts() {
        guard let snapshot else { return }
        totalCount = snapshot.assets.filter { $0.kind != .other }.count
        migratedCount = snapshot.assets.filter { state.migrated[$0.id] != nil }.count
        let kinds = Dictionary(uniqueKeysWithValues: snapshot.assets.map { ($0.id, $0.kind) })
        failures = state.failures
            .filter { state.migrated[$0.key] == nil && kinds[$0.key] != nil }
            .map { (id: $0.key, message: $0.value) }
            .sorted { $0.id < $1.id }
    }

    private func persist() {
        do { try store.save(state) }
        catch { fpLog.error("PhotosMigration: saving progress failed: \(error.localizedDescription, privacy: .public)") }
    }
}
