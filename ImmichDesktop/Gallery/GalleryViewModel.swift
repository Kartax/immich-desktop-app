import Foundation
import Observation

/// Window-owned destination, Asset selection and lazy paging. Only All Photos
/// has month sections and a date anchor.
@MainActor
@Observable
final class GalleryViewModel {
    enum Destination: Hashable {
        case allPhotos, people, places, albums
        case person(id: String, name: String)
        case country(String)
        case city(country: String, city: String)
        case album(id: String, name: String)

        var parent: Self? {
            switch self {
            case .person: return .people
            case .country: return .places
            case .city(let country, _): return .country(country)
            case .album: return .albums
            default: return nil
            }
        }

        var sidebarDestination: Self { parent?.sidebarDestination ?? self }

        var title: String {
            switch self {
            case .allPhotos: return "All Photos"
            case .people: return "People"
            case .places: return "Places"
            case .albums: return "Albums"
            case .person(_, let name), .country(let name), .city(_, let name), .album(_, let name):
                return name
            }
        }

        var showsAssets: Bool {
            switch self {
            case .allPhotos, .person, .city, .album: return true
            default: return false
            }
        }
    }

    struct Entry: Identifiable {
        let destination: Destination
        var id: Destination { destination }
        var title: String { destination.title }
    }

    enum Phase {
        case notConfigured
        case loading
        case loaded
        case empty
        case error(String)
    }

    struct Section: Identifiable {
        let id: String       // month key "2025-06", or "unknown"
        let title: String    // "June 2025" / "Unknown Date"
        var assets: [ImmichAsset]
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

    private(set) var destination: Destination = .allPhotos
    private(set) var entries: [Entry] = []
    private(set) var phase: Phase = .loading
    private(set) var selectionScope = UUID()
    private(set) var moreError: String?
    /// Flat, newest-first list of everything loaded so far (drives detail prev/next).
    private(set) var assets: [ImmichAsset] = []
    /// The same assets grouped by month for the grid's section headers.
    private(set) var sections: [Section] = []
    private(set) var isLoadingMore = false
    /// All months with photo counts (one cheap buckets call), for the jump menu.
    private(set) var yearGroups: [YearGroup] = []
    /// Non-nil while showing a jumped-to timeline window (ISO `takenBefore` date).
    private(set) var anchor: String?
    /// Asset selection is limited to Assets already loaded in this destination.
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
    private var sectionIndexByKey: [String: Int] = [:]
    private let makeClient: () -> ImmichClient?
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

    init(makeClient: @escaping () -> ImmichClient? = { ImmichClient() }) {
        self.makeClient = makeClient
    }

    func navigate(to destination: Destination) async {
        guard destination != self.destination else { return }
        self.destination = destination
        if let client {
            await loadDestination(using: client)
        } else {
            await initialLoad()
        }
    }

    func goBack() async {
        guard let parent = destination.parent else { return }
        await navigate(to: parent)
    }

    func setPagingSuspended(_ suspended: Bool) {
        pagingSuspended = suspended
        guard !suspended, pagingNeedsRepair else { return }
        pagingNeedsRepair = false
        let gen = generation
        Task {
            guard gen == generation else { return }
            if let last = assets.last {
                await loadMoreIfNeeded(after: last)
            } else {
                await loadFirstPage(forGeneration: gen)
            }
        }
    }

    func removeConfirmedAssets(_ assetIDs: [String]) {
        guard !assetIDs.isEmpty else { return }
        let ids = Set(assetIDs)
        consumedUploadIDs.formUnion(ids)
        guard destination.showsAssets, client != nil else { return }
        switch phase {
        case .loading, .loaded, .empty: break
        default: return
        }
        generation += 1
        isLoadingMore = false
        moreError = nil
        removeSelectedAssets(assetIDs)
        let survivors = assets.filter { !ids.contains($0.id) }
        assets = []
        pagingNeedsRepair = true
        sections = []
        seenIds = []
        indexById = [:]
        sectionIndexByKey = [:]
        append(survivors, nextPage: 1)
        phase = assets.isEmpty ? .loading : .loaded
        if destination == .allPhotos, let client {
            let gen = generation
            Task { await loadYearGroups(using: client, generation: gen) }
        }
    }

    /// Merge exact completion metadata into the loaded date window, without
    /// fetching timeline pages or moving navigation. Offset repair stays lazy.
    func mergeUploadedAssets(_ uploaded: [ImmichAsset] = []) async {
        guard destination == .allPhotos, let client, !pagingSuspended else { return }
        switch phase {
        case .loaded, .empty: await mergeCompletions(uploaded, client: client)
        default: return
        }
    }

    private func mergeCompletions(_ uploaded: [ImmichAsset], client: ImmichClient) async {
        let candidates = (uploaded + ((try? UploadActivity.completedAssets(client: client)) ?? []))
            .filter { !consumedUploadIDs.contains($0.id) }
        guard !candidates.isEmpty else { return }
        generation += 1
        let gen = generation
        isLoadingMore = false
        moreError = nil
        let windowAnchor = anchor
        let oldestDate = assets.last?.fileCreatedAt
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
        sections = []
        seenIds = []
        indexById = [:]
        sectionIndexByKey = [:]
        append(ordered, nextPage: repairPage)
        phase = assets.isEmpty ? .empty : .loaded
        let buckets = try? await client.monthBuckets()
        guard gen == generation else { return }
        if let buckets { yearGroups = Self.groupBuckets(buckets) }
    }

    func initialLoad() async {
        client = makeClient()
        guard let client else {
            resetList(to: nil)
            yearGroups = []
            phase = .notConfigured
            return
        }
        await loadDestination(using: client)
    }

    private func loadDestination(using client: ImmichClient) async {
        let gen = resetList(to: nil)
        yearGroups = []
        phase = .loading
        let destination = destination

        if destination == .allPhotos {
            // The first page is authoritative for older upload handoffs.
            consumedUploadIDs = Set(((try? UploadActivity.completedAssets(client: client)) ?? []).map(\.id))
            async let buckets: Void = loadYearGroups(using: client, generation: gen)
            await loadFirstPage(forGeneration: gen)
            await buckets
            guard gen == generation else { return }
            await mergeUploadedAssets()
        } else if destination.showsAssets {
            await loadFirstPage(forGeneration: gen)
        } else {
            do {
                let entries: [Entry]
                switch destination {
                case .people:
                    entries = try await client.people().compactMap { person in
                        person.name.map { Entry(destination: .person(id: person.id, name: $0)) }
                    }
                case .places:
                    entries = try await client.countries().map { Entry(destination: .country($0)) }
                case .country(let country):
                    entries = try await client.cities(inCountry: country).map {
                        Entry(destination: .city(country: country, city: $0))
                    }
                case .albums:
                    entries = try await client.albums().map {
                        Entry(destination: .album(id: $0.id, name: $0.albumName))
                    }
                default: return
                }
                guard gen == generation else { return }
                self.entries = entries
                phase = entries.isEmpty ? .empty : .loaded
            } catch {
                guard gen == generation else { return }
                phase = .error(error.localizedDescription)
            }
        }
    }

    private func loadYearGroups(using client: ImmichClient, generation gen: Int) async {
        guard let buckets = try? await client.monthBuckets(), gen == generation else { return }
        yearGroups = Self.groupBuckets(buckets)
    }

    /// Re-anchors the timeline at the given month ("2024-03"); nil returns to the
    /// latest photos. Loads a single page starting there — nothing in between.
    func jump(toMonth month: String?) async {
        guard destination == .allPhotos, client != nil else { return }
        let loadGeneration = resetList(
            to: month.map { ImmichClient.monthRange($0).before }
        )
        phase = .loading
        await loadFirstPage(forGeneration: loadGeneration)
    }


    /// Pagination trigger, called from every cell's `.onAppear`.
    func loadMoreIfNeeded(after asset: ImmichAsset) async {
        guard moreError == nil, triggerIds.contains(asset.id) else { return }
        await loadMore()
    }

    func retryLoadingMore() async {
        guard moreError != nil else { return }
        await loadMore()
    }

    private func loadMore() async {
        guard !pagingSuspended, let page = nextPage, !isLoadingMore, let client else { return }
        isLoadingMore = true
        moreError = nil
        let gen = generation
        defer { if gen == generation { isLoadingMore = false } }
        var candidate: Int? = page
        // Replaying offset pages after deletion can yield only already-loaded rows.
        while let page = candidate, !pagingSuspended, gen == generation {
            do {
                let result = try await assetPage(page, using: client)
                guard gen == generation else { return }
                let previousCount = assets.count
                append(result.assets, nextPage: result.nextPage)
                if assets.count > previousCount { return }
                candidate = result.nextPage
            } catch {
                guard gen == generation else { return }
                moreError = error.localizedDescription
                return
            }
        }
    }

    private func assetPage(_ number: Int, using client: ImmichClient) async throws
        -> (assets: [ImmichAsset], nextPage: Int?) {
        let size = Self.pageSize
        let page: ImmichClient.AssetPage
        switch destination {
        case .allPhotos:
            return try await client.assetsPage(page: number, size: size, takenBefore: anchor)
        case .person(let id, _):
            page = try await client.assets(forPerson: id, page: number, size: size)
        case .city(let country, let city):
            page = try await client.assets(inCity: city, country: country, page: number, size: size)
        case .album(let id, _):
            page = try await client.assets(inAlbum: id, page: number, size: size)
        default:
            preconditionFailure("An overview cannot load Asset pages")
        }
        return (page.assets, page.nextPage)
    }

    func index(of asset: ImmichAsset) -> Int? { indexById[asset.id] }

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
            let page = try await assetPage(1, using: client)
            guard expectedGeneration == generation else { return }
            append(page.assets, nextPage: page.nextPage)
            phase = assets.isEmpty ? .empty : .loaded
        } catch {
            guard expectedGeneration == generation else { return }
            phase = .error(error.localizedDescription)
        }
    }

    @discardableResult
    private func resetList(to newAnchor: String?) -> Int {
        generation += 1
        selectionScope = UUID()
        anchor = newAnchor
        clearSelection()
        entries = []
        moreError = nil
        assets = []
        sections = []
        seenIds = []
        triggerIds = []
        indexById = [:]
        sectionIndexByKey = [:]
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
            guard destination == .allPhotos else { continue }
            let key = asset.fileCreatedAt.map { String($0.prefix(7)) } ?? "unknown"
            if let i = sectionIndexByKey[key] {
                sections[i].assets.append(asset)
            } else {
                sectionIndexByKey[key] = sections.count
                sections.append(Section(id: key, title: Self.monthTitle(key), assets: [asset]))
            }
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

    private static let monthTitleFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "MMMM yyyy"
        return f
    }()

    private static let monthNameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "MMMM"
        return f
    }()

    private static func monthTitle(_ key: String) -> String {
        guard let date = monthKeyFormatter.date(from: key) else { return "Unknown Date" }
        return monthTitleFormatter.string(from: date)
    }

    private static func monthName(_ key: String) -> String {
        guard let date = monthKeyFormatter.date(from: key) else { return key }
        return monthNameFormatter.string(from: date)
    }
}
