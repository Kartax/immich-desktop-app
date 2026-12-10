import CoreSpotlight
import Foundation
import UniformTypeIdentifiers
import os

/// Puts the library in Spotlight, so searching a person, place, date or file name
/// finds Immich photos; choosing one opens it in the gallery. Text only (no
/// thumbnails), because the library can hold hundreds of thousands of Assets.
///
/// A full pass runs on first use, after a server or key change, and weekly (so trashed
/// Assets drop out); in between, only Assets updated since the last pass are re-indexed.
@MainActor @Observable
final class SpotlightIndexer {
    static let shared = SpotlightIndexer()
    private static let log = Logger(subsystem: "org.kartax.ImmichDesktop", category: "Spotlight")

    private(set) var status = ""
    private(set) var isRunning = false
    private var task: Task<Void, Never>?
    private var timer: Timer?

    struct State: Codable {
        var connectionID: String
        var indexedThrough: String?
        var lastFullPass: Date?
        var count: Int
    }

    private static var stateURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Spotlight", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    private static func loadState() -> State? {
        guard let url = stateURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    private static func saveState(_ state: State) {
        guard let url = stateURL, let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Starts or stops indexing to match the setting; safe to call repeatedly.
    func apply() {
        guard AppConfig.spotlightIndexing else {
            stopAndRemove()
            return
        }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
                Task { @MainActor in SpotlightIndexer.shared.runPass() }
            }
        }
        if let state = Self.loadState(), status.isEmpty {
            status = "\(state.count.formatted()) items in Spotlight"
        }
        runPass()
    }

    private func stopAndRemove() {
        timer?.invalidate()
        timer = nil
        task?.cancel()
        task = nil
        isRunning = false
        if let url = Self.stateURL { try? FileManager.default.removeItem(at: url) }
        CSSearchableIndex.default().deleteAllSearchableItems { _ in }
        status = ""
    }

    func runPass() {
        guard task == nil, AppConfig.spotlightIndexing, let client = ImmichClient() else { return }
        isRunning = true
        task = Task { @MainActor in
            await index(with: client)
            isRunning = false
            task = nil
        }
    }

    private func index(with client: ImmichClient) async {
        let index = CSSearchableIndex.default()
        let previous = Self.loadState()
        let full = previous == nil || previous?.connectionID != client.connectionID
            || previous?.indexedThrough == nil
            || (previous?.lastFullPass ?? .distantPast) < Date().addingTimeInterval(-7 * 86400)
        let startedAt = ISO8601DateFormatter().string(from: Date())
        var filters: [String: Any] = ["withPeople": true]
        if !full, let since = previous?.indexedThrough { filters["updatedAfter"] = since }
        Self.log.info("Spotlight pass started, full=\(full, privacy: .public)")
        do {
            if full { try await index.deleteAllSearchableItems() }
            var count = full ? 0 : (previous?.count ?? 0)
            var page: Int? = 1
            while let current = page {
                try Task.checkCancellation()
                let result = try await client.search(query: nil, filters: filters, page: current, size: 1000)
                let items = result.assets.map { Self.item(for: $0, domain: client.connectionID) }
                if !items.isEmpty { try await index.indexSearchableItems(items) }
                if full { count += items.count }
                status = full ? "Adding to Spotlight: \(count.formatted())…" : "Updating Spotlight…"
                page = result.nextPage
            }
            Self.saveState(State(connectionID: client.connectionID, indexedThrough: startedAt,
                                 lastFullPass: full ? Date() : previous?.lastFullPass, count: count))
            status = "\(count.formatted()) items in Spotlight"
            Self.log.info("Spotlight pass finished, items=\(count, privacy: .public)")
        } catch is CancellationError {
        } catch {
            Self.log.error("Spotlight pass failed: \(error.localizedDescription, privacy: .public)")
            status = "Spotlight update stopped: \(error.localizedDescription)"
        }
    }

    // MARK: - Items

    static func item(for asset: ImmichAsset, domain: String) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: asset.type == "VIDEO" ? .movie : .image)
        let text = Self.text(for: asset)
        attributes.title = text.title
        attributes.displayName = text.title
        attributes.contentDescription = text.description
        attributes.keywords = text.keywords
        attributes.contentCreationDate = text.date
        attributes.city = asset.exifInfo?.city
        attributes.stateOrProvince = asset.exifInfo?.state
        attributes.country = asset.exifInfo?.country
        if let lat = asset.exifInfo?.latitude, let lon = asset.exifInfo?.longitude {
            attributes.latitude = NSNumber(value: lat)
            attributes.longitude = NSNumber(value: lon)
        }
        let item = CSSearchableItem(uniqueIdentifier: asset.id, domainIdentifier: domain, attributeSet: attributes)
        item.expirationDate = .distantFuture
        return item
    }

    struct Text: Equatable {
        let title: String
        let description: String
        let keywords: [String]
        let date: Date?
    }

    /// What Spotlight shows and matches for an Asset. Pure, so it is testable.
    nonisolated static func text(for asset: ImmichAsset) -> Text {
        let people = (asset.people ?? []).compactMap(\.name).filter { !$0.isEmpty }
        let exif = asset.exifInfo
        let placeParts = [exif?.city, exif?.state, exif?.country].compactMap { $0 }.filter { !$0.isEmpty }
        let date = parseDate(exif?.dateTimeOriginal ?? asset.localDateTime ?? asset.fileCreatedAt)
        let caption = exif?.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var titleParts: [String] = []
        if !people.isEmpty {
            titleParts.append(people.count > 3 ? people.prefix(3).joined(separator: ", ") + " +\(people.count - 3)"
                                               : people.joined(separator: ", "))
        }
        if let city = placeParts.first { titleParts.append(city) }
        let title = !caption.isEmpty ? caption : (titleParts.isEmpty ? asset.originalFileName : titleParts.joined(separator: " · "))

        var lines: [String] = []
        if let date { lines.append(date.formatted(date: .long, time: .shortened)) }
        if !placeParts.isEmpty { lines.append(placeParts.joined(separator: ", ")) }
        lines.append(asset.originalFileName)

        var keywords = people + placeParts + [asset.originalFileName, "Immich", asset.type == "VIDEO" ? "video" : "photo"]
        if let date {
            keywords += [date.formatted(.dateTime.year()), date.formatted(.dateTime.month(.wide))]
        }
        if let model = exif?.model { keywords.append(model) }
        if !caption.isEmpty { keywords.append(caption) }
        return Text(title: title, description: lines.joined(separator: "\n"), keywords: keywords, date: date)
    }

    nonisolated static func parseDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return precise.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
