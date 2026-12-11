import FileProvider
import Foundation

/// Reports album folders whose keep-downloaded state changed, through the
/// working set, so the system picks up their new content policy without a
/// domain reset. A restart re-reports once, which is harmless.
enum OfflineAlbumReporter {
    private static let lock = NSLock()
    private static var reportedRevision: Int?

    /// Nil when nothing changed since the last report, or the server can't be
    /// reached: the change stays pending and must not fail the working set.
    static func pendingFolders(client: ImmichClient) async -> (folders: [FileProviderItem], revision: Int)? {
        let offline = AppConfig.offlineAlbums
        // Reporting an album folder would add it to Finder even with Albums hidden.
        guard AppConfig.showAlbums,
              lock.withLock({ reportedRevision }) != offline.revision else { return nil }
        let wanted = offline.reportable
        guard !wanted.isEmpty else { return ([], offline.revision) }
        do {
            let folders = try await client.albums()
                .filter { wanted.contains($0.id) }
                .map { FileProviderItem(album: $0, offline: offline) }
            return (folders, offline.revision)
        } catch {
            fpLog.error("offline albums not reported: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    static func markReported(_ revision: Int) {
        lock.withLock { reportedRevision = revision }
    }

    private static var requestedAlbums: Set<String> = []
    private static var downloadTask: Task<Void, Never>?

    /// The keep-downloaded policy alone leaves fetching to macOS's background
    /// downloader, which can wait for hours. Ask for every original of each
    /// newly kept album now; a restarted extension asks again, which also
    /// picks up photos added to the album since.
    static func requestDownloads(client: ImmichClient) {
        lock.withLock {
            guard downloadTask == nil else { return }
            downloadTask = Task.detached(priority: .utility) {
                await downloadNewlyKeptAlbums(client: client)
                lock.withLock { downloadTask = nil }
            }
        }
    }

    private static func downloadNewlyKeptAlbums(client: ImmichClient) async {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: AppConfig.domainIdentifier),
            displayName: AppConfig.domainDisplayName)
        guard let manager = NSFileProviderManager(for: domain) else { return }
        while true {
            let pinned = AppConfig.offlineAlbums.pinned
            let next = lock.withLock { () -> String? in
                requestedAlbums.formIntersection(pinned)
                return pinned.subtracting(requestedAlbums).sorted().first
            }
            guard let albumID = next else { return }
            lock.withLock { _ = requestedAlbums.insert(albumID) }
            do {
                let assets = try await allAssets(inAlbum: albumID, client: client)
                let order = ItemEnumerator.offlineDownloadOrder(
                    albumID: albumID, assets: assets, groupingMode: AppConfig.albumGroupingMode)
                var failed = 0
                for identifier in order {
                    guard AppConfig.offlineAlbums.isPinned(albumID) else { break }
                    do {
                        try await manager.requestDownloadForItem(withIdentifier: identifier)
                    } catch {
                        failed += 1
                        fpLog.error("offline download of \(identifier.rawValue, privacy: .public) not requested: \(error.localizedDescription, privacy: .public)")
                    }
                }
                fpLog.info("offline album \(albumID, privacy: .public): requested \(order.count - failed, privacy: .public)/\(order.count, privacy: .public)")
            } catch {
                // Retried on the next working-set pass or extension start.
                lock.withLock { _ = requestedAlbums.remove(albumID) }
                fpLog.error("offline album \(albumID, privacy: .public) not listed: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
    }

    private static func allAssets(inAlbum albumID: String, client: ImmichClient) async throws -> [ImmichAsset] {
        var assets: [ImmichAsset] = []
        var seen = Set<String>()
        var page: Int? = 1
        var visited = Set<Int>()
        while let number = page, visited.insert(number).inserted {
            let result = try await client.assets(inAlbum: albumID, page: number, size: 1000)
            assets += result.assets.filter { seen.insert($0.id).inserted }
            page = result.nextPage
        }
        return assets
    }
}
