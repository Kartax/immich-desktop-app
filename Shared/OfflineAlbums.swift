import Foundation

/// Albums the user keeps downloaded. The app edits this; the File Provider
/// extension turns it into each album folder's content policy and reports the
/// changed folders through the working set.
struct OfflineAlbums: Codable, Equatable {
    static let touchedLimit = 100

    private(set) var pinned: Set<String> = []
    /// Bumped on every change, so the extension knows when to re-report folders.
    private(set) var revision = 0
    /// Recently changed albums, unpinned ones included: an unpin must still be
    /// reported after the extension restarts and forgets what it last sent.
    private(set) var touched: [String] = []

    func isPinned(_ albumID: String) -> Bool { pinned.contains(albumID) }

    /// Albums whose folders the extension re-reports after a change.
    var reportable: Set<String> { pinned.union(touched) }

    /// Returns false when the album already had that state.
    @discardableResult
    mutating func set(_ albumID: String, pinned keep: Bool) -> Bool {
        guard keep != pinned.contains(albumID) else { return false }
        if keep { pinned.insert(albumID) } else { pinned.remove(albumID) }
        touched.removeAll { $0 == albumID }
        touched.append(albumID)
        if touched.count > Self.touchedLimit {
            touched.removeFirst(touched.count - Self.touchedLimit)
        }
        revision += 1
        return true
    }
}
