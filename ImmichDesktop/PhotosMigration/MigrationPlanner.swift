import Foundation

/// Plain, PhotoKit-free planning for the Photos library migration, so the
/// "what is left" logic is unit-tested without a Photos library or a server.

struct LocalAsset: Equatable {
    enum Kind: String, Codable { case photo, video, other }
    let id: String
    let kind: Kind
    let isFavorite: Bool
}

struct LocalAlbum: Equatable {
    let id: String
    let title: String
    let assetIDs: [String]
}

struct LibrarySnapshot: Equatable {
    var assets: [LocalAsset]
    var albums: [LocalAlbum]

    var photoCount: Int { assets.filter { $0.kind == .photo }.count }
    var videoCount: Int { assets.filter { $0.kind == .video }.count }
    var favoriteCount: Int { assets.filter(\.isFavorite).count }
}

/// Persisted progress, scoped to one Immich server (not the API key, which users
/// rotate to add the permissions this migration needs).
struct MigrationState: Codable, Equatable {
    var serverBase: String?
    /// PHAsset localIdentifier to the Immich id of its primary file.
    var migrated: [String: String] = [:]
    /// PHAsset localIdentifier to the reason its last attempt failed.
    var failures: [String: String] = [:]
    var favoritesApplied: Set<String> = []
    /// Photos album localIdentifier to Immich album id.
    var albumMap: [String: String] = [:]
    /// Photos album localIdentifier to the local asset ids already added to it.
    var albumMembersAdded: [String: Set<String>] = [:]
    var albumFailures: [String: String] = [:]
}

struct AlbumAction: Equatable {
    let localAlbumID: String
    let name: String
    /// Set when the album already exists in Immich (mapped earlier or matched by name).
    let immichAlbumID: String?
    let localAssetIDs: [String]
    let immichAssetIDs: [String]
}

enum MigrationPlanner {
    /// Assets not yet migrated, in library order. Previously failed assets are included
    /// so resuming retries them; the server dedupes anything that did arrive.
    static func remaining(_ snapshot: LibrarySnapshot, state: MigrationState) -> [LocalAsset] {
        snapshot.assets.filter { state.migrated[$0.id] == nil && $0.kind != .other }
    }

    static func batches<T>(_ items: [T], size: Int) -> [[T]] {
        guard size > 0 else { return items.isEmpty ? [] : [items] }
        return stride(from: 0, to: items.count, by: size).map {
            Array(items[$0..<min($0 + size, items.count)])
        }
    }

    /// Immich ids of migrated favorites whose flag has not been applied yet.
    static func pendingFavorites(_ snapshot: LibrarySnapshot, state: MigrationState) -> [(localID: String, immichID: String)] {
        snapshot.assets.compactMap { asset in
            guard asset.isFavorite, !state.favoritesApplied.contains(asset.id),
                  let immichID = state.migrated[asset.id] else { return nil }
            return (asset.id, immichID)
        }
    }

    /// One action per album that still has migrated members to add. An album mapped
    /// earlier wins over a name match; among name matches the first existing album wins.
    static func albumActions(_ snapshot: LibrarySnapshot, state: MigrationState,
                             existing: [(id: String, name: String)]) -> [AlbumAction] {
        snapshot.albums.compactMap { album in
            let done = state.albumMembersAdded[album.id] ?? []
            var localIDs: [String] = []
            var immichIDs: [String] = []
            var seen = Set<String>()
            for id in album.assetIDs where !done.contains(id) && seen.insert(id).inserted {
                guard let immichID = state.migrated[id] else { continue }
                localIDs.append(id)
                immichIDs.append(immichID)
            }
            let target = state.albumMap[album.id]
                ?? existing.first { $0.name == album.title }?.id
            guard !localIDs.isEmpty else { return nil }
            return AlbumAction(localAlbumID: album.id, name: album.title, immichAlbumID: target,
                               localAssetIDs: localIDs, immichAssetIDs: immichIDs)
        }
    }

    /// Records a finished batch. `results` maps a local id to its Immich id on success
    /// or to an error message on failure.
    static func record(_ results: [String: Result<String, MigrationFailure>], into state: inout MigrationState) {
        for (id, result) in results {
            switch result {
            case .success(let immichID):
                state.migrated[id] = immichID
                state.failures[id] = nil
            case .failure(let failure):
                state.failures[id] = failure.message
            }
        }
    }
}

struct MigrationFailure: Error, Equatable {
    let message: String
}

/// App-only JSON file in Application Support, replaced atomically.
struct MigrationStore {
    let url: URL

    static var `default`: MigrationStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return MigrationStore(url: base.appendingPathComponent("PhotosMigration/state.json"))
    }

    func load() -> MigrationState {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(MigrationState.self, from: data) else { return MigrationState() }
        return state
    }

    func save(_ state: MigrationState) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(state).write(to: url, options: .atomic)
    }
}
