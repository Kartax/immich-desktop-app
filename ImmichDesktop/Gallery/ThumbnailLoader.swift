import AppKit

/// Loads and caches asset images for the gallery. One instance per gallery window,
/// released together with its cache when the window closes.
@MainActor
final class ThumbnailLoader {
    let client: ImmichClient?

    private let cache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<NSImage, Error>] = [:]
    private var generations: [String: Int] = [:]

    /// Shared by every gallery window, so thumbnails survive closing the window and
    /// relaunching the app. The server's Cache-Control and ETag decide when a stored
    /// thumbnail is revalidated; decoded images stay in the per-window `cache`.
    private static let diskSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Thumbnails", isDirectory: true)
        configuration.urlCache = URLCache(memoryCapacity: 0, diskCapacity: 1_000_000_000,
                                          directory: directory)
        return URLSession(configuration: configuration)
    }()

    init() {
        client = ImmichClient()
        // Bounds decoded-image memory; evicted entries are simply refetched.
        cache.countLimit = 1000
    }


    func invalidate(assetIDs: [String]) {
        for id in assetIDs {
            for size in [ImmichClient.ThumbnailSize.thumbnail, .preview] {
                let key = cacheKey(id, size)
                generations[key as String, default: 0] += 1
                inFlight.removeValue(forKey: key as String)?.cancel()
                cache.removeObject(forKey: key)
                if let client {
                    Self.diskSession.configuration.urlCache?
                        .removeCachedResponse(for: client.thumbnailRequest(id: id, size: size))
                }
            }
        }
    }
    /// Cache-only lookup, e.g. for showing the grid thumb while the preview loads.
    func cachedImage(for id: String, size: ImmichClient.ThumbnailSize = .thumbnail) -> NSImage? {
        cache.object(forKey: cacheKey(id, size))
    }

    func image(for id: String, size: ImmichClient.ThumbnailSize = .thumbnail) async throws -> NSImage {
        try await load(cacheKey(id, size)) { try await $0.thumbnail(id: id, size: size, session: Self.diskSession) }
    }

    /// A person's face crop, for Explore.
    func personImage(for personID: String) async throws -> NSImage {
        try await load("person-\(personID)" as NSString) { try await $0.personThumbnail(id: personID) }
    }

    private func load(_ key: NSString,
                      fetch: @escaping @Sendable (ImmichClient) async throws -> Data) async throws -> NSImage {
        if let cached = cache.object(forKey: key) { return cached }
        if let running = inFlight[key as String] { return try await running.value }
        guard let client else { throw URLError(.userAuthenticationRequired) }
        let generation = generations[key as String, default: 0]
        let task = Task<NSImage, Error> { [cache] in
            defer {
                if generations[key as String, default: 0] == generation {
                    inFlight[key as String] = nil
                }
            }
            let data = try await fetch(client)
            try Task.checkCancellation()
            guard generations[key as String, default: 0] == generation else {
                throw CancellationError()
            }
            guard let image = NSImage(data: data) else {
                throw URLError(.cannotDecodeContentData)
            }
            cache.setObject(image, forKey: key)
            return image
        }
        inFlight[key as String] = task
        return try await task.value
    }

    private func cacheKey(_ id: String, _ size: ImmichClient.ThumbnailSize) -> NSString {
        "\(id)-\(size.rawValue)" as NSString
    }
}
