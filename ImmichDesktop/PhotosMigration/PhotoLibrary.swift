import Foundation
import Photos

/// The only file that talks to PhotoKit; everything else works on `LibrarySnapshot`.
enum PhotoLibrary {
    struct ExportedFile {
        let url: URL
        let isPrimary: Bool
    }

    enum ExportError: Error, LocalizedError {
        case assetMissing, noOriginal
        var errorDescription: String? {
            switch self {
            case .assetMissing: return "The item is no longer in the Photos library."
            case .noOriginal: return "Photos has no original file for this item."
            }
        }
    }

    static var authorization: PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    static func requestAuthorization() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    /// Reads identifiers and flags only; no file data is touched. Run off the main actor.
    static func snapshot() -> LibrarySnapshot {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        var assets: [LocalAsset] = []
        let fetched = PHAsset.fetchAssets(with: options)
        assets.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            let kind: LocalAsset.Kind
            switch asset.mediaType {
            case .image: kind = .photo
            case .video: kind = .video
            default: kind = .other
            }
            assets.append(LocalAsset(id: asset.localIdentifier, kind: kind, isFavorite: asset.isFavorite))
        }
        var albums: [LocalAlbum] = []
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        collections.enumerateObjects { collection, _, _ in
            let members = PHAsset.fetchAssets(in: collection, options: nil)
            var ids: [String] = []
            ids.reserveCapacity(members.count)
            members.enumerateObjects { asset, _, _ in ids.append(asset.localIdentifier) }
            albums.append(LocalAlbum(id: collection.localIdentifier,
                                     title: collection.localizedTitle ?? "Untitled Album", assetIDs: ids))
        }
        return LibrarySnapshot(assets: assets, albums: albums)
    }

    /// Writes the original file(s) of one asset into `directory`. The first returned
    /// file is the primary one; a Live Photo also yields its paired video.
    /// Originals only: edits made in Photos are not applied.
    static func export(localID: String, into directory: URL) async throws -> [ExportedFile] {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject else {
            throw ExportError.assetMissing
        }
        let resources = PHAssetResource.assetResources(for: asset)
        func first(_ types: [PHAssetResourceType]) -> PHAssetResource? {
            for type in types { if let match = resources.first(where: { $0.type == type }) { return match } }
            return nil
        }
        var chosen: [PHAssetResource] = []
        switch asset.mediaType {
        case .video:
            if let video = first([.video, .fullSizeVideo]) { chosen = [video] }
        case .image:
            if let photo = first([.photo, .alternatePhoto, .fullSizePhoto]) {
                chosen = [photo]
                if asset.mediaSubtypes.contains(.photoLive), let paired = first([.pairedVideo]) {
                    chosen.append(paired)
                }
            }
        default:
            break
        }
        guard !chosen.isEmpty else { throw ExportError.noOriginal }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true   // originals that live only in iCloud
        var files: [ExportedFile] = []
        for (index, resource) in chosen.enumerated() {
            let url = directory.appendingPathComponent(safeFilename(resource.originalFilename))
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
            files.append(ExportedFile(url: url, isPrimary: index == 0))
        }
        return files
    }

    private static func safeFilename(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return cleaned.isEmpty ? "file" : cleaned
    }
}
