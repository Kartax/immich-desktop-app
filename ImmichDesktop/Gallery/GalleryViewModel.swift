import Foundation
import Observation

/// Paged loader for the gallery's Asset lists: the "All Photos" timeline, and the
/// favorites, archive, album, person and place lists the sidebar switches between.
/// Unlike the File Provider path this never materializes the whole library: one page
/// up front, more on demand while scrolling (`loadMoreIfNeeded`). "Jump to month"
/// re-anchors the timeline with a `takenBefore` date, so no intervening pages are fetched.
@MainActor
@Observable
final class GalleryViewModel {
    /// Which Assets are listed. Every source pages the same way, so selection,
    /// deduplication and stale-load handling are shared.
    enum Source: Hashable {
        case timeline
        case favorites
        /// Uploaded in the last 30 days.
        case recentlyAdded
        case mediaType(ImmichClient.MediaType)
        case archive
        case trash
        /// A fixed set, such as a memory or a map cluster, in the given order.
        case assets(ids: [String])
        case album(id: String)
        case person(id: String)
        case tag(id: String)
        case city(city: String, country: String)
        /// Smart (CLIP) search results, best match first.
        case search(query: String)

        var isSearch: Bool {
            if case .search = self { return true }
            return false
        }
    }

    enum Phase {
        case notConfigured
        case loading
        case loaded
        case empty
        case error(String)

        var isError: Bool {
            if case .error = self { return true }
            return false
        }
    }

    struct MonthEntry: Identifiable {
        let id: String       // month key "2025-06"
        let title: String    // "June"
        let count: Int
    }

    struct YearGroup: Identifiable {
        let id: String       // "2025"
        let months: [MonthEntry]
    }

    /// A favorite or archive change, applied to loaded Assets and sent to Immich.
    enum AssetChange {
        case favorite(Bool)
        case archive(Bool)
        /// Trash only: back to where the Assets were before deletion.
        case restore
        /// Trash only: deleted for good.
        case deletePermanently
        case removeFromAlbum(id: String)
        case removeTag(id: String)
        /// Sent through `session`, a PIN-unlocked sign-in; API keys cannot lock Assets.
        case moveToLocked(session: ImmichClient)
    }

    private(set) var phase: Phase = .loading
    /// Whether the API key may change favorites and archive (`asset.update`);
    /// nil when the server cannot say, in which case the actions stay enabled.
    private(set) var canUpdateAssets: Bool?
    private(set) var source: Source = .timeline
    /// Flat, newest-first list of everything loaded so far (drives detail prev/next).
    private(set) var assets: [ImmichAsset] = []
    /// The same assets grouped by month and day for the grid's headers.
    private var grouping = TimelineGrouping()
    var sections: [TimelineMonth] { grouping.months }
    private(set) var isLoadingMore = false
    /// All months with photo counts (one cheap buckets call), for the jump menu.
    private(set) var yearGroups: [YearGroup] = []
    /// Non-nil while showing a jumped-to timeline window (ISO `takenBefore` date).
    private(set) var anchor: String?
    /// Asset selection is limited to Asset IDs already loaded in this timeline window.
    private(set) var selectedAssetIDs = Set<String>()
    var selectionCount: Int { selectedAssetIDs.count }
    var selectedAssets: [ImmichAsset] {
        assets.filter { selectedAssetIDs.contains($0.id) }
    }
    private var selectionAnchorID: String?
    /// Retryable Assets not loaded yet are selected as their pages arrive.
    private var pendingSelectionIDs = Set<String>()

    private static let pageSize = 200
    private static let triggerWindow = 40

    private var nextPage: Int? = 1
    private var seenIds = Set<String>()
    /// Ids of the trailing assets; a cell from this window appearing means the user
    /// is near the end of the loaded data and the next page should be fetched.
    private var triggerIds = Set<String>()
    private var indexById: [String: Int] = [:]
    private var client: ImmichClient?
    private var consumedUploadIDs = Set<String>()
    /// Bumped on every reset so in-flight page and bucket loads can detect they
    /// became stale and must not mutate the new timeline.
    private var generation = 0

    /// Paging is paused during mutations; confirmed deletion shifts every later
    /// offset page. Restart from page one, deduplicating against surviving rows.
    private var pagingSuspended = false

    private var pagingNeedsRepair = false
    var connectionID: String? { client?.connectionID }

    func setPagingSuspended(_ suspended: Bool) {
        pagingSuspended = suspended
        guard !suspended, pagingNeedsRepair else { return }
        pagingNeedsRepair = false
        if !suspended, let last = assets.last {
            loadMoreIfNeeded(after: last)
        } else if !suspended, assets.isEmpty, nextPage != nil, client != nil {
            let gen = generation
            Task { await loadFirstPage(forGeneration: gen) }
        }
    }

    func removeConfirmedAssets(_ assetIDs: [String]) {
        guard !assetIDs.isEmpty else { return }
        let ids = Set(assetIDs)
        consumedUploadIDs.formUnion(ids)
        generation += 1
        isLoadingMore = false
        removeSelectedAssets(assetIDs)
        let survivors = assets.filter { !ids.contains($0.id) }
        assets = []
        pagingNeedsRepair = true
        grouping = TimelineGrouping()
        seenIds = []
        indexById = [:]
        append(survivors, nextPage: 1)
        phase = assets.isEmpty ? .empty : .loaded
        yearGroups = []
        let gen = generation
        Task {
            guard let client else { return }
            let buckets = (try? await client.monthBuckets()) ?? []
            guard gen == generation else { return }
            yearGroups = Self.groupBuckets(buckets)
        }
    }

    /// Applies `change` to the loaded Assets at once, then sends it to Immich.
    /// On failure the previous values come back and the error is rethrown. On
    /// success, Assets that no longer belong in this list (archived out of the
    /// timeline, unfavorited out of Favorites, …) leave it.
    func apply(_ change: AssetChange, to ids: [String]) async throws {
        guard let client, !ids.isEmpty else { return }
        let previous = ids.compactMap { id in indexById[id].map { assets[$0] } }
        setLocally(change, for: ids)
        do {
            switch change {
            case .favorite(let value):
                try await client.updateAssets(ids: ids, isFavorite: value)
            case .archive(let value):
                try await client.updateAssets(ids: ids, visibility: value ? "archive" : "timeline")
            case .restore:
                try await client.restoreFromTrash(ids: ids)
            case .deletePermanently:
                try await client.deletePermanently(ids: ids)
            case .removeFromAlbum(let albumID):
                try await client.removeAssets(ids: ids, fromAlbum: albumID)
            case .removeTag(let tagID):
                try await client.untagAssets(ids: ids, tagID: tagID)
            case .moveToLocked(let session):
                try await session.updateAssets(ids: ids, visibility: "locked")
            }
        } catch {
            restoreLocally(previous)
            throw error
        }
        if Self.removes(change, from: source) {
            removeConfirmedAssets(ids.filter { indexById[$0] != nil })
        }
    }

    /// Replaces a loaded Asset with the server's current copy after an edit.
    func refresh(assetID: String) async {
        guard let client, let i = indexById[assetID],
              let fresh = try? await client.asset(id: assetID),
              let j = indexById[assetID], j == i else { return }
        assets[i] = fresh
        regroup()
    }

    /// Whether Assets with `change` applied drop out of a list of `source`.
    /// Album lists include archived Assets, so they keep them.
    static func removes(_ change: AssetChange, from source: Source) -> Bool {
        switch (change, source) {
        case (.archive(let archived), .archive): return !archived
        case (.archive(let archived), .timeline), (.archive(let archived), .favorites),
             (.archive(let archived), .recentlyAdded), (.archive(let archived), .mediaType),
             (.archive(let archived), .person), (.archive(let archived), .city),
             (.archive(let archived), .tag),
             (.archive(let archived), .search):
            return archived
        case (.favorite(let favorite), .favorites): return !favorite
        case (.restore, .trash), (.deletePermanently, .trash): return true
        case (.removeFromAlbum(let removed), .album(let shown)): return removed == shown
        case (.removeTag(let removed), .tag(let shown)): return removed == shown
        case (.moveToLocked, .trash): return false
        case (.moveToLocked, _): return true
        default: return false
        }
    }

    private func setLocally(_ change: AssetChange, for ids: [String]) {
        for id in ids {
            guard let i = indexById[id] else { continue }
            switch change {
            case .favorite(let value): assets[i].isFavorite = value
            case .archive(let value): assets[i].visibility = value ? "archive" : "timeline"
            case .restore, .deletePermanently, .removeFromAlbum, .removeTag, .moveToLocked: break
            }
        }
        regroup()
    }

    private func restoreLocally(_ previous: [ImmichAsset]) {
        for asset in previous {
            guard let i = indexById[asset.id] else { continue }
            assets[i].isFavorite = asset.isFavorite
            assets[i].visibility = asset.visibility
        }
        regroup()
    }

    /// The month/day groups hold copies of the Assets; rebuild them after edits.
    private func regroup() {
        grouping = TimelineGrouping()
        for asset in assets { grouping.append(asset) }
    }

    /// Merge exact completion metadata into the loaded date window, without
    /// fetching timeline pages or moving navigation. Offset repair stays lazy.
    func mergeUploadedAssets(_ uploaded: [ImmichAsset] = []) async {
        // Uploads land in the timeline; other lists pick them up when reopened.
        guard let client, !pagingSuspended, source == .timeline else { return }
        switch phase {
        case .loaded, .empty: await mergeCompletions(uploaded, client: client)
        default: return
        }
    }

    private func mergeCompletions(_ uploaded: [ImmichAsset], client: ImmichClient) async {
        generation += 1
        let gen = generation
        isLoadingMore = false
        let windowAnchor = anchor
        let oldestDate = assets.last?.fileCreatedAt
        let candidates = (uploaded + ((try? UploadActivity.completedAssets(client: client)) ?? []))
            .filter { !consumedUploadIDs.contains($0.id) }
        guard !candidates.isEmpty else { return }
        consumedUploadIDs.formUnion(candidates.map(\.id))
        let repairPage = nextPage.map { max(1, $0 - 1) }
            ?? max(1, (assets.count + Self.pageSize - 1) / Self.pageSize)
        var merged = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        for asset in candidates {
            let date = asset.fileCreatedAt
            if let windowAnchor, let date, date >= windowAnchor { continue }
            if let oldestDate, let date, date < oldestDate { continue }
            merged[asset.id] = asset
        }
        let ordered = merged.values.sorted {
            let lhs = $0.fileCreatedAt ?? ""
            let rhs = $1.fileCreatedAt ?? ""
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
        assets = []
        grouping = TimelineGrouping()
        seenIds = []
        indexById = [:]
        append(ordered, nextPage: repairPage)
        phase = assets.isEmpty ? .empty : .loaded
        let buckets = try? await client.monthBuckets()
        guard gen == generation else { return }
        if let buckets { yearGroups = Self.groupBuckets(buckets) }
    }

    func initialLoad() async {
        let loadGeneration = resetList(to: nil)
        self.client = nil
        guard let client = ImmichClient() else {
            guard loadGeneration == generation else { return }
            phase = .notConfigured
            return
        }
        self.client = client
        // The server load is authoritative for historical handoff records.
        // Capture before suspending so uploads completed during the load remain new.
        consumedUploadIDs = Set(((try? UploadActivity.completedAssets(client: client)) ?? []).map(\.id))
        guard loadGeneration == generation else { return }
        phase = .loading
        // The buckets feed only the jump menu — fetched alongside page 1, and a
        // failure just leaves the menu empty instead of failing the gallery.
        async let buckets = client.monthBuckets()
        async let updatePermission = client.keyHasPermission("asset.update")
        await loadFirstPage(forGeneration: loadGeneration)
        let groups = Self.groupBuckets((try? await buckets) ?? [])
        let canUpdate = await updatePermission
        guard loadGeneration == generation else { return }
        yearGroups = groups
        canUpdateAssets = canUpdate
        await mergeUploadedAssets()
    }

    /// Re-anchors the timeline at the given month ("2024-03"); nil returns to the
    /// latest photos. Loads a single page starting there — nothing in between.
    func jump(toMonth month: String?) async {
        guard client != nil else { return }
        let loadGeneration = resetList(
            to: month.map { ImmichClient.monthRange($0).before }
        )
        source = .timeline
        phase = .loading
        await loadFirstPage(forGeneration: loadGeneration)
    }

    /// Lists another source from its first page. Loads still running for the
    /// previous source are discarded.
    func show(_ newSource: Source) async {
        guard client != nil, newSource != source || phase.isError else { return }
        let loadGeneration = resetList(to: nil)
        source = newSource
        phase = .loading
        await loadFirstPage(forGeneration: loadGeneration)
    }


    /// Pagination trigger, called from every cell's `.onAppear`.
    func loadMoreIfNeeded(after asset: ImmichAsset) {
        guard !pagingSuspended, let page = nextPage,
              !isLoadingMore, triggerIds.contains(asset.id) else { return }
        isLoadingMore = true
        let gen = generation
        let anchor = anchor
        let source = source
        Task {
            defer { if gen == generation { isLoadingMore = false } }
            guard let client else { return }
            var candidate: Int? = page
            // Replaying offset pages after a deletion may contain only already
            // loaded rows. Continue until reaching new rows or the actual end.
            while let page = candidate, !pagingSuspended, gen == generation {
                do {
                    let result = try await Self.fetchPage(
                        page, from: source, anchor: anchor, client: client)
                    guard gen == generation else { return }
                    let previousCount = assets.count
                    append(result.assets, nextPage: result.nextPage)
                    if assets.count > previousCount { return }
                    candidate = result.nextPage
                } catch {
                    return // Keep this page retryable; never advance on failure.
                }
            }
        }
    }

    func index(of asset: ImmichAsset) -> Int? { indexById[asset.id] }

    /// Month key ("2025-06") of a loaded Asset, for the scrubber's position marker.
    func monthKey(ofAssetID id: String) -> String? {
        indexById[id].flatMap { TimelineGrouping.dayKey(for: assets[$0]) }.map { String($0.prefix(7)) }
    }

    func isSelected(_ assetID: String) -> Bool {
        selectedAssetIDs.contains(assetID)
    }

    /// Toggles one loaded Asset or adds the inclusive loaded range from the current
    /// anchor. Shift-range selection never clears non-contiguous existing selection.
    func toggleSelection(of assetID: String, withShift: Bool) {
        guard let targetIndex = indexById[assetID] else { return }
        pendingSelectionIDs.remove(assetID)

        if withShift,
           let anchorID = selectionAnchorID,
           let anchorIndex = indexById[anchorID] {
            let range = min(anchorIndex, targetIndex)...max(anchorIndex, targetIndex)
            selectedAssetIDs.formUnion(assets[range].map(\.id))
            return
        }

        if !selectedAssetIDs.insert(assetID).inserted {
            selectedAssetIDs.remove(assetID)
        }
        // A regular toggle establishes the next range anchor. A valid Shift
        // range keeps its existing anchor so repeated ranges remain predictable.
        selectionAnchorID = assetID
    }


    func clearSelection() {
        selectedAssetIDs.removeAll()
        pendingSelectionIDs.removeAll()

        selectionAnchorID = nil
    }

    /// Removes Assets that completed successfully while leaving failed and unfinished
    /// Assets selected for a retry.
    func removeSelectedAssets(_ assetIDs: [String]) {
        let ids = Set(assetIDs)
        selectedAssetIDs.subtract(ids)
        if let selectionAnchorID, ids.contains(selectionAnchorID) {
            self.selectionAnchorID = nil
        }
        pendingSelectionIDs.subtract(ids)
    }

    /// Reconnects retryable Assets from a retained operation result. Only
    /// Assets already loaded into this timeline are selected immediately; later
    /// pages select matching IDs as they arrive.
    func restoreSelection(for assetIDs: [String]) {
        pendingSelectionIDs = Set(assetIDs)
        selectedAssetIDs.formUnion(
            assets.compactMap { pendingSelectionIDs.contains($0.id) ? $0.id : nil }
        )
    }

    private func loadFirstPage(forGeneration expectedGeneration: Int) async {
        guard expectedGeneration == generation, let client else { return }
        do {
            let page = try await Self.fetchPage(1, from: source, anchor: anchor, client: client)
            guard expectedGeneration == generation else { return }
            append(page.assets, nextPage: page.nextPage)
            phase = assets.isEmpty ? .empty : .loaded
        } catch {
            guard expectedGeneration == generation else { return }
            phase = .error(error.localizedDescription)
        }
    }

    private static func fetchPage(_ page: Int, from source: Source, anchor: String?,
                                  client: ImmichClient) async throws -> (assets: [ImmichAsset], nextPage: Int?) {
        let result: ImmichClient.AssetPage
        switch source {
        case .timeline:
            // Exif carries the dimensions the justified rows need.
            return try await client.assetsPage(page: page, size: pageSize, takenBefore: anchor, withExif: true)
        case .favorites:
            result = try await client.favoritesPage(page: page, size: pageSize)
        case .recentlyAdded:
            result = try await client.recentlyAddedPage(page: page, size: pageSize)
        case .mediaType(let mediaType):
            result = try await client.assets(ofMediaType: mediaType, page: page, size: pageSize)
        case .archive:
            result = try await client.archivePage(page: page, size: pageSize)
        case .trash:
            result = try await client.trashPage(page: page, size: pageSize)
        case .assets(let ids):
            let start = (page - 1) * pageSize
            guard start < ids.count else { return ([], nil) }
            let end = min(start + pageSize, ids.count)
            let assets = try await client.assets(ids: Array(ids[start..<end]))
            return (assets, end < ids.count ? page + 1 : nil)
        case .album(let id):
            result = try await client.assets(inAlbum: id, page: page, size: pageSize)
        case .person(let id):
            result = try await client.assets(forPerson: id, page: page, size: pageSize)
        case .tag(let id):
            result = try await client.assets(withTag: id, page: page, size: pageSize)
        case .city(let city, let country):
            result = try await client.assets(inCity: city, country: country, page: page, size: pageSize)
        case .search(let query):
            result = try await client.smartSearch(query: query, page: page, size: pageSize)
        }
        return (result.assets, result.nextPage)
    }

    @discardableResult
    private func resetList(to newAnchor: String?) -> Int {
        generation += 1
        anchor = newAnchor
        selectedAssetIDs = []
        selectionAnchorID = nil
        pendingSelectionIDs = []

        assets = []
        grouping = TimelineGrouping()
        seenIds = []
        triggerIds = []
        indexById = [:]
        nextPage = 1
        isLoadingMore = false
        pagingNeedsRepair = false
        return generation
    }

    private func append(_ newAssets: [ImmichAsset], nextPage: Int?) {
        self.nextPage = nextPage
        for asset in newAssets {
            // A live library can shift page boundaries mid-scroll; a duplicate id
            // would crash ForEach, so drop repeats here.
            guard seenIds.insert(asset.id).inserted else { continue }
            indexById[asset.id] = assets.count
            if pendingSelectionIDs.contains(asset.id) {
                selectedAssetIDs.insert(asset.id)
            }
            assets.append(asset)
            grouping.append(asset)
        }
        triggerIds = Set(assets.suffix(Self.triggerWindow).map(\.id))
    }

    /// Buckets → years (newest first) with their months, for the jump menu.
    private static func groupBuckets(_ buckets: [ImmichTimeBucket]) -> [YearGroup] {
        var monthsByYear: [String: [MonthEntry]] = [:]
        for bucket in buckets {
            let key = String(bucket.timeBucket.prefix(7))
            guard key.count == 7 else { continue }
            let entry = MonthEntry(id: key, title: monthName(key), count: bucket.count)
            monthsByYear[String(key.prefix(4)), default: []].append(entry)
        }
        return monthsByYear.keys.sorted(by: >).map { year in
            YearGroup(id: year, months: monthsByYear[year]!.sorted { $0.id > $1.id })
        }
    }

    private static let monthKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM"
        return f
    }()

    private static let monthNameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "MMMM"
        return f
    }()

    private static func monthName(_ key: String) -> String {
        guard let date = monthKeyFormatter.date(from: key) else { return key }
        return monthNameFormatter.string(from: date)
    }
}
