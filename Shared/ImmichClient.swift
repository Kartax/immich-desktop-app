import Foundation
import CryptoKit
import os

let fpLog = Logger(subsystem: "org.kartax.ImmichDesktop", category: "fileprovider")

/// Lightweight client for the Immich REST API. Mutations are app-owned and opt-in.
struct ImmichClient {
    struct AssetPage {
        let assets: [ImmichAsset]
        let nextPage: Int?
        let total: Int?
    }

    let baseURL: URL      // ends with .../api
    let apiKey: String
    let configurationVersion: Int
    let session: URLSession
    /// A signed-in session's token, sent instead of the API key when set. Only the
    /// Locked Folder uses one: Immich opens it to PIN-unlocked sessions, never to API keys.
    var sessionToken: String?

    /// A credential-scoped, non-secret journal/cache namespace; never store the key.
    let connectionID: String

    private static func fingerprint(baseURL: URL, apiKey: String) -> String {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let scheme = components?.scheme?.lowercased()
        let host = components?.host?.lowercased()
        components?.scheme = scheme
        components?.host = host
        if (components?.scheme == "https" && components?.port == 443)
            || (components?.scheme == "http" && components?.port == 80) {
            components?.port = nil
        }
        let normalized = components?.string ?? baseURL.absoluteString
        return SHA256.hash(data: Data((normalized + "\u{0}" + apiKey).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    init?(serverURL: String, apiKey: String, configurationVersion: Int = 0,
          session: URLSession = .shared) {
        var s = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if !s.hasSuffix("/api") { s += "/api" }
        guard let url = URL(string: s) else { return nil }
        self.baseURL = url
        self.apiKey = apiKey
        self.configurationVersion = configurationVersion
        self.session = session
        self.connectionID = Self.fingerprint(baseURL: url, apiKey: apiKey)
    }

    /// Initializes from the shared App Group configuration.
    init?() {
        guard let connection = AppConfig.connection else {
            fpLog.info("ImmichClient(): serverURL=nil, hasKey=false")
            fpLog.error("ImmichClient(): configuration missing – notAuthenticated")
            return nil
        }
        fpLog.info("ImmichClient(): serverURL=\(connection.serverURL, privacy: .public), hasKey=true")
        self.init(serverURL: connection.serverURL, apiKey: connection.apiKey,
                  configurationVersion: connection.configurationVersion)
    }

    func request(_ path: String) -> URLRequest {
        let url = URL(string: baseURL.absoluteString + "/" + path)!
        var req = URLRequest(url: url)
        if let sessionToken {
            req.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        } else {
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    /// Lightweight reachability + auth probe used by the connection monitor.
    /// Hits `/albums` and throws unless it returns 200. Must use an endpoint covered by
    /// the required API-key scopes (`album.read`) — e.g. `/users/me` would 403 with our
    /// key and make the status icon look perpetually disconnected.
    func checkConnection() async throws {
        let (_, response) = try await URLSession.shared.data(for: request("albums"))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.userAuthenticationRequired)
        }
    }

    func albums() async throws -> [ImmichAlbum] {
        let (data, _) = try await URLSession.shared.data(for: request("albums"))
        return try JSONDecoder().decode([ImmichAlbum].self, from: data)
    }

    /// The albums that contain `assetID`.
    func albums(containing assetID: String) async throws -> [ImmichAlbum] {
        let (data, response) = try await session.data(for: request("albums?assetId=\(assetID)"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([ImmichAlbum].self, from: data)
    }

    func createAlbum(name: String, assetIDs: [String] = []) async throws -> ImmichAlbum {
        var req = request("albums")
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["albumName": name, "assetIds": assetIDs])
        let (data, response) = try await session.data(for: req)
        guard let code = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(ImmichAlbum.self, from: data)
    }

    func renameAlbum(id: String, to name: String) async throws {
        try await send("albums/\(id)", method: "PATCH", body: ["albumName": name])
    }

    /// Deletes the album only; its Assets stay in the library.
    func deleteAlbum(id: String) async throws {
        try await send("albums/\(id)", method: "DELETE", body: nil)
    }

    func addAssets(ids: [String], toAlbum albumID: String) async throws {
        try await send("albums/\(albumID)/assets", method: "PUT", body: ["ids": ids])
    }

    func removeAssets(ids: [String], fromAlbum albumID: String) async throws {
        try await send("albums/\(albumID)/assets", method: "DELETE", body: ["ids": ids])
    }

    /// Album metadata only. Since Immich v3 the album response no longer contains
    /// the asset list — fetch assets via `assets(inAlbum:)` instead.
    func album(id: String) async throws -> ImmichAlbum {
        let (data, _) = try await URLSession.shared.data(for: request("albums/\(id)"))
        return try JSONDecoder().decode(ImmichAlbum.self, from: data)
    }

    /// One page of album assets via metadata search (the v3 replacement for the
    /// removed `assets` field of GET /albums/{id}). No visibility filter: albums
    /// include archived assets, matching the old endpoint's behavior.
    func assets(inAlbum albumId: String, page: Int, size: Int) async throws -> AssetPage {
        return try await searchPage([
            "albumIds": [albumId],
            "withExif": true,
        ], page: page, size: size)
    }

    func asset(id: String) async throws -> ImmichAsset {
        let (data, _) = try await URLSession.shared.data(for: request("assets/\(id)"))
        return try JSONDecoder().decode(ImmichAsset.self, from: data)
    }

    enum DeletionPermission: Equatable, Sendable {
        case allowed
        case missing
        case unknown(String)
    }

    enum TrashPolicy: Equatable, Sendable {
        case enabled(days: Int?)
        case disabled
        case unknown
    }

    enum DeletionError: Error, LocalizedError, Equatable, Sendable {
        case rejected(statusCode: Int)
        case authentication(statusCode: Int)
        case uncertain(String)

        var errorDescription: String? {
            switch self {
            case .rejected(let code):
                return "Immich rejected this Asset (HTTP \(code)). It may be unavailable or not owned by you."
            case .authentication(let code):
                return "Immich rejected the API key or its deletion permission (HTTP \(code)). No further requests were sent."
            case .uncertain(let message):
                return message
            }
        }
    }

    enum AssetDeletionState: Equatable, Sendable {
        case active
        case deleted
        case unknown(String)
    }

    func deletionPermission() async -> DeletionPermission {
        struct Key: Decodable { let permissions: [String] }
        do {
            let (data, response) = try await session.data(for: request("api-keys/me"))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                return .unknown("This server cannot report this key's permissions. Verify deletion access in Immich before opting in.")
            }
            let key = try JSONDecoder().decode(Key.self, from: data)
            return key.permissions.contains("asset.delete") || key.permissions.contains("all")
                ? .allowed : .missing
        } catch {
            return .unknown("The API key's permissions could not be checked. Verify deletion access in Immich before opting in.")
        }
    }

    func trashPolicy() async -> TrashPolicy {
        struct Features: Decodable { let trash: Bool }
        struct Config: Decodable { let trashDays: Int? }
        do {
            var featuresRequest = request("server/features")
            featuresRequest.setValue(nil, forHTTPHeaderField: "x-api-key")
            let (data, response) = try await session.data(for: featuresRequest)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return .unknown }
            guard try JSONDecoder().decode(Features.self, from: data).trash else { return .disabled }
            var configRequest = request("server/config")
            configRequest.setValue(nil, forHTTPHeaderField: "x-api-key")
            guard let (configData, configResponse) = try? await session.data(for: configRequest),
                  (configResponse as? HTTPURLResponse)?.statusCode == 200,
                  let config = try? JSONDecoder().decode(Config.self, from: configData) else {
                return .enabled(days: nil)
            }
            return .enabled(days: config.trashDays.flatMap { $0 >= 0 ? $0 : nil })
        } catch {
            return .unknown
        }
    }

    /// Exactly one Asset per request. A non-204 response is never treated as success.
    func deleteAsset(id: String) async throws {
        struct Body: Encodable { let ids: [String]; let force = false }
        var req = request("assets")
        req.httpMethod = "DELETE"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Body(ids: [id]))
        let response: URLResponse
        do {
            (_, response) = try await session.data(for: req)
        } catch {
            // Timeouts, cancellation and transport errors can occur after mutation.
            throw DeletionError.uncertain("The connection ended without a confirmed outcome. Check this Asset in Immich; it will not be retried automatically.")
        }
        guard let code = (response as? HTTPURLResponse)?.statusCode else {
            throw DeletionError.uncertain("Immich returned an unrecognized response. Check this Asset in Immich.")
        }
        switch code {
        case 204: return
        case 401, 403: throw DeletionError.authentication(statusCode: code)
        // Immich's DTO/access guard rejects 400 before mutation. Other responses,
        // including unexpected 2xx and server/proxy failures, remain ambiguous.
        case 400:
            throw DeletionError.rejected(statusCode: code)
        default:
            throw DeletionError.uncertain("Immich returned HTTP \(code) without confirming deletion. Check this Asset in Immich; it will not be retried automatically.")
        }
    }

    private struct AssetState: Decodable {
        let isTrashed: Bool?
        let status: String?

        var deletionState: AssetDeletionState {
            if isTrashed == true || status == "trashed" || status == "deleted" { return .deleted }
            if status == "active" || (status == nil && isTrashed == false) { return .active }
            return .unknown("Immich did not provide an unambiguous Asset state. Check the Asset in Immich.")
        }
    }

    /// A missing/inaccessible Asset is not proof of deletion: access may have changed.
    func deletionState(id: String) async -> AssetDeletionState {
        do {
            let (data, response) = try await session.data(for: request("assets/\(id)"))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                return .unknown("The Asset's state could not be read. Check the Asset and Trash in Immich.")
            }
            return try JSONDecoder().decode(AssetState.self, from: data).deletionState
        } catch {
            return .unknown("The Asset's state could not be read. Check the Asset and Trash in Immich.")
        }
    }

    /// Used by Finder to recognize later restores without serving trashed content.
    func activeAsset(id: String) async throws -> ImmichAsset {
        let (data, response) = try await session.data(for: request("assets/\(id)"))
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              try JSONDecoder().decode(AssetState.self, from: data).deletionState == .active else {
            throw URLError(.resourceUnavailable)
        }
        return try JSONDecoder().decode(ImmichAsset.self, from: data)
    }

    /// Downloads the original into a temporary file and returns its URL.
    /// The caller owns the returned file and is responsible for removing or moving it.
    func downloadOriginal(id: String) async throws -> URL {
        let destination = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString)
        return try await downloadOriginal(id: id, to: destination)
    }

    /// Downloads the original into the caller-provided temporary destination.
    /// Keeping ownership explicit lets a Download batch remove all of its artifacts
    /// when a transfer is cancelled or fails.
    func downloadOriginal(id: String, to destination: URL) async throws -> URL {
        try await downloadFile(id: id, edited: false, to: destination).url
    }

    /// Downloads the original, or with `edited` the version with Immich's edits
    /// applied (servers without photo editing ignore the parameter and send the
    /// original). An edited file can have another format than the original, so
    /// the server's filename is returned for its extension.
    func downloadFile(id: String, edited: Bool,
                      to destination: URL) async throws -> (url: URL, suggestedFilename: String?) {
        let path = edited ? "assets/\(id)/original?edited=true" : "assets/\(id)/original"
        let (temporaryURL, response) = try await URLSession.shared.download(for: request(path))
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard let statusCode = (response as? HTTPURLResponse)?.statusCode,
              (200...299).contains(statusCode) else {
            throw URLError(.badServerResponse)
        }
        try Task.checkCancellation()
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporaryURL, to: destination)
        return (destination, response.suggestedFilename)
    }

    /// Server-generated image sizes for GET /assets/{id}/thumbnail. `fullsize` is
    /// deliberately absent — it only exists on newer Immich servers.
    enum ThumbnailSize: String {
        case thumbnail   // small, for grid tiles
        case preview     // larger, for enlarged views
    }

    func thumbnail(id: String, size: ThumbnailSize = .thumbnail,
                   session: URLSession = .shared) async throws -> Data {
        let (data, _) = try await session.data(for: thumbnailRequest(id: id, size: size))
        return data
    }

    /// Also the key under which a caching session stores the thumbnail. Immich
    /// serves the unedited image unless asked for the edited one; servers without
    /// photo editing ignore the parameter.
    func thumbnailRequest(id: String, size: ThumbnailSize) -> URLRequest {
        request("assets/\(id)/thumbnail?size=\(size.rawValue)&edited=true")
    }

    /// URL + auth header for streaming a video with AVPlayer (the server transcodes
    /// when needed). Inject the headers via `AVURLAssetHTTPHeaderFieldsKey`.
    func videoPlaybackResource(id: String) -> (url: URL, headers: [String: String]) {
        (URL(string: baseURL.absoluteString + "/assets/\(id)/video/playback")!,
         sessionToken.map { ["Authorization": "Bearer \($0)"] } ?? ["x-api-key": apiKey])
    }

    // MARK: - Timeline (All Photos by year/month)

    /// Buckets are month-granularity by default; the former `size=MONTH` parameter
    /// was removed in v3 (Zod rejects unknown query parameters).
    func monthBuckets() async throws -> [ImmichTimeBucket] {
        let (data, _) = try await URLSession.shared.data(
            for: request("timeline/buckets"))
        return try JSONDecoder().decode([ImmichTimeBucket].self, from: data)
    }

    /// One page of the global "All Photos" timeline, newest first. The gallery pages
    /// in more while scrolling instead of materializing the whole library.
    /// `takenBefore` anchors the timeline at a date (gallery "jump to month") without
    /// loading any intervening pages.
    /// `withExif` adds the dimensions a justified layout needs, at the cost of a larger response.
    func assetsPage(page: Int, size: Int = 200,
                    takenBefore: String? = nil,
                    withExif: Bool = false) async throws -> (assets: [ImmichAsset], nextPage: Int?) {
        var body: [String: Any] = [
            // Since v3 the search defaults to any visibility (archived, hidden, …);
            // pin it to keep the timeline showing only timeline-visible assets.
            "visibility": "timeline",
        ]
        if let takenBefore { body["takenBefore"] = takenBefore }
        if withExif { body["withExif"] = true }
        let result = try await searchPage(body, page: page, size: size)
        return (result.assets, result.nextPage)
    }

    /// One page of assets from a month ("YYYY-MM") via metadata search.
    func assets(inMonth month: String, page: Int, size: Int) async throws -> AssetPage {
        let (after, before) = ImmichClient.monthRange(month)
        return try await searchPage([
            "takenAfter": after,
            "takenBefore": before,
            "withExif": true,   // provides exifInfo.fileSizeInByte – otherwise size 0, no download
            "visibility": "timeline",   // v3 defaults to any visibility; keep archived/hidden out
        ], page: page, size: size)
    }

    /// One page of favorites, as on the web: archived favorites appear under Archive only.
    func favoritesPage(page: Int, size: Int) async throws -> AssetPage {
        return try await searchPage([
            "isFavorite": true,
            "withExif": true,
            "visibility": "timeline",
        ], page: page, size: size)
    }

    /// One page of videos (`.video`) or Live Photos (`.livePhoto`), newest taken first;
    /// archived ones appear under Archive only.
    func assets(ofMediaType mediaType: MediaType, page: Int, size: Int) async throws -> AssetPage {
        var filters: [String: Any] = ["withExif": true, "visibility": "timeline"]
        switch mediaType {
        case .video: filters["type"] = "VIDEO"
        case .livePhoto: filters["isMotion"] = true
        }
        return try await searchPage(filters, page: page, size: size)
    }

    /// The kinds of Asset Immich's metadata search can pick out (v1.135+).
    enum MediaType: Hashable {
        case video, livePhoto
    }

    /// One page of the Locked Folder, newest taken first. Needs a client whose
    /// `sessionToken` belongs to a PIN-unlocked session.
    func lockedPage(page: Int, size: Int) async throws -> AssetPage {
        try await searchPage(["withExif": true, "visibility": "locked"], page: page, size: size)
    }

    /// Assets uploaded in the last `days` days, newest taken first (metadata search can
    /// only order by date taken), as on the web: archived ones appear under Archive only.
    func recentlyAddedPage(page: Int, size: Int, days: Int = ImmichClient.recentlyAddedDays,
                           now: Date = Date()) async throws -> AssetPage {
        try await searchPage([
            "createdAfter": ImmichClient.recentlyAddedCutoff(days: days, now: now),
            "withExif": true,
            "visibility": "timeline",
        ], page: page, size: size)
    }

    static let recentlyAddedDays = 30

    /// The upload date (`createdAt`) a recently added Asset must be on or after.
    static func recentlyAddedCutoff(days: Int, now: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: now.addingTimeInterval(-Double(days) * 86_400))
    }

    /// Assets in the trash, most recently taken first.
    func trashPage(page: Int, size: Int) async throws -> AssetPage {
        try await searchPage([
            "withExif": true,
            "trashedAfter": "1970-01-01T00:00:00.000Z",
        ], page: page, size: size, withDeleted: true)
    }

    func restoreFromTrash(ids: [String]) async throws {
        try await send("trash/restore/assets", method: "POST", body: ["ids": ids])
    }

    func restoreAllFromTrash() async throws {
        try await send("trash/restore", method: "POST", body: nil)
    }

    func emptyTrash() async throws {
        try await send("trash/empty", method: "POST", body: nil)
    }

    /// Skips the trash: the Assets are gone for good.
    func deletePermanently(ids: [String]) async throws {
        try await send("assets", method: "DELETE", body: ["ids": ids, "force": true])
    }

    /// A JSON request whose only result is its 2xx status.
    func send(_ path: String, method: String, body: [String: Any]?) async throws {
        var req = request(path)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (_, response) = try await session.data(for: req)
        guard let code = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else {
            throw URLError(.badServerResponse)
        }
    }

    /// Sets the capture date and/or location. `dateTimeOriginal` is ISO 8601 with
    /// the UTC offset the photo was taken in, which Immich keeps as its time zone.
    func updateAsset(id: String, dateTimeOriginal: String? = nil,
                     latitude: Double? = nil, longitude: Double? = nil,
                     description: String? = nil) async throws {
        var body: [String: Any] = [:]
        if let description { body["description"] = description }
        if let dateTimeOriginal { body["dateTimeOriginal"] = dateTimeOriginal }
        if let latitude, let longitude {
            body["latitude"] = latitude
            body["longitude"] = longitude
        }
        guard !body.isEmpty else { return }
        try await send("assets/\(id)", method: "PATCH", body: body)
    }

    static func normalizedAngle(_ degrees: Int) -> Int { ((degrees % 360) + 360) % 360 }

    /// Every geotagged Asset as a map point (GET /map/markers).
    func mapMarkers() async throws -> [ImmichMapMarker] {
        let (data, response) = try await session.data(for: request("map/markers"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([ImmichMapMarker].self, from: data)
    }

    func memories() async throws -> [ImmichMemory] {
        let (data, response) = try await session.data(for: request("memories"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([ImmichMemory].self, from: data)
    }

    /// The Assets for `ids`, fetched concurrently, in the order given; missing ones are skipped.
    func assets(ids: [String]) async throws -> [ImmichAsset] {
        try await withThrowingTaskGroup(of: (Int, ImmichAsset?).self) { group in
            var results = [ImmichAsset?](repeating: nil, count: ids.count)
            var next = 0
            func add() {
                guard next < ids.count else { return }
                let (index, id) = (next, ids[next])
                next += 1
                group.addTask { (index, try? await self.asset(id: id)) }
            }
            for _ in 0..<min(8, ids.count) { add() }
            while let (index, asset) = try await group.next() {
                results[index] = asset
                add()
            }
            return results.compactMap { $0 }
        }
    }

    func archivePage(page: Int, size: Int) async throws -> AssetPage {
        return try await searchPage([
            "withExif": true,
            "visibility": "archive",
        ], page: page, size: size)
    }

    /// One page of POST /api/search/smart (CLIP search) results, best match first.
    func smartSearch(query: String, page: Int, size: Int) async throws -> AssetPage {
        return try await searchPage([
            "query": query,
            "withExif": true,
            "visibility": "timeline",   // v3 defaults to any visibility; keep archived/hidden out
        ], page: page, size: size, path: "search/smart", ordered: false)
    }

    /// Metadata search, or CLIP smart search when `query` is set, with caller-supplied
    /// filters (personIds, albumIds, city, takenAfter, type, isFavorite, …). Visibility
    /// defaults to the timeline, as the v3 server would otherwise include hidden Assets,
    /// except in album searches.
    func search(query: String?, filters: [String: Any], page: Int, size: Int) async throws -> AssetPage {
        var body = filters
        body["withExif"] = true
        // Album searches stay unfiltered: an album's archived Assets belong to it.
        if body["visibility"] == nil, body["albumIds"] == nil { body["visibility"] = "timeline" }
        guard let query, !query.isEmpty else {
            return try await searchPage(body, page: page, size: size)
        }
        body["query"] = query
        return try await searchPage(body, page: page, size: size, path: "search/smart", ordered: false)
    }

    // MARK: - Duplicates

    /// Every duplicate set the server has found. Not paged by the server.
    func duplicates() async throws -> [ImmichDuplicateGroup] {
        let (data, response) = try await session.data(for: request("duplicates"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([ImmichDuplicateGroup].self, from: data)
    }

    struct DuplicateResolution: Equatable {
        let duplicateID: String
        let keep: [String]
        let trash: [String]
    }

    /// Keeps `keep` and trashes (or, with the server's trash off, deletes) `trash` per set.
    /// Returns the ids of the sets the server could not resolve.
    func resolveDuplicates(_ resolutions: [DuplicateResolution]) async throws -> Set<String> {
        struct Result: Decodable { let id: String; let success: Bool }
        var req = request("duplicates/resolve")
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["groups": resolutions.map {
            ["duplicateId": $0.duplicateID, "keepAssetIds": $0.keep, "trashAssetIds": $0.trash]
        }])
        let (data, response) = try await session.data(for: req)
        guard let code = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else {
            throw URLError(.badServerResponse)
        }
        let results = (try? JSONDecoder().decode([Result].self, from: data)) ?? []
        return Set(results.filter { !$0.success }.map(\.id))
    }

    /// Marks sets as not duplicates; their Assets stay as they are.
    func dismissDuplicates(ids: [String]) async throws {
        try await send("duplicates", method: "DELETE", body: ["ids": ids])
    }

    // MARK: - Asset updates (need the optional `asset.update` key permission)

    /// Whether the API key grants `permission`; nil when the server cannot say.
    func keyHasPermission(_ permission: String) async -> Bool? {
        struct Key: Decodable { let permissions: [String] }
        guard let (data, response) = try? await session.data(for: request("api-keys/me")),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let key = try? JSONDecoder().decode(Key.self, from: data) else { return nil }
        return key.permissions.contains(permission) || key.permissions.contains("all")
    }

    func updateAssets(ids: [String], isFavorite: Bool) async throws {
        try await updateAssets(["ids": ids, "isFavorite": isFavorite])
    }

    /// `visibility` is "timeline", "archive", or "locked" (the last, and moving Assets
    /// out of the Locked Folder, only through a PIN-unlocked session).
    func updateAssets(ids: [String], visibility: String) async throws {
        try await updateAssets(["ids": ids, "visibility": visibility])
    }

    private func updateAssets(_ body: [String: Any]) async throws {
        var req = request("assets")
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await session.data(for: req)
        guard let code = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else {
            throw URLError(.badServerResponse)
        }
    }

    // MARK: - Persons

    /// GET /api/people — returns only visible, named persons.
    func people() async throws -> [ImmichPerson] {
        let (data, _) = try await URLSession.shared.data(for: request("people"))
        let resp = try JSONDecoder().decode(ImmichPeopleResponse.self, from: data)
        return resp.people.filter { ($0.isHidden ?? false) == false && !($0.name ?? "").isEmpty }
    }

    /// One page of every person, named or not, in the server's order (most faces first);
    /// hidden people too when `withHidden`.
    func peoplePage(page: Int, size: Int = 500, withHidden: Bool = true) async throws -> (people: [ImmichPerson], hasNextPage: Bool, total: Int?) {
        struct Page: Decodable { let people: [ImmichPerson]; let hasNextPage: Bool?; let total: Int? }
        let (data, response) = try await session.data(for: request("people?withHidden=\(withHidden)&page=\(page)&size=\(size)"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let decoded = try JSONDecoder().decode(Page.self, from: data)
        return (decoded.people, decoded.hasNextPage ?? false, decoded.total)
    }

    /// How many Assets show the person.
    func personAssetCount(id: String) async throws -> Int {
        struct Statistics: Decodable { let assets: Int }
        let (data, response) = try await session.data(for: request("people/\(id)/statistics"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Statistics.self, from: data).assets
    }

    func updatePerson(id: String, name: String? = nil, isHidden: Bool? = nil) async throws {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let isHidden { body["isHidden"] = isHidden }
        guard !body.isEmpty else { return }
        try await send("people/\(id)", method: "PUT", body: body)
    }

    /// Merges `others` into `target`, whose name is kept. Uses POST /people/merge and
    /// falls back to the older per-person endpoint on servers without it.
    func mergePeople(into target: String, others: [String]) async throws {
        guard !others.isEmpty else { return }
        var req = request("people/merge")
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["ids": [target] + others])
        let (_, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200...299).contains(code) { return }
        guard code == 404 || code == 405 else { throw URLError(.badServerResponse) }
        try await send("people/\(target)/merge", method: "POST", body: ["ids": others])
    }

    /// The person's face crop (JPEG).
    func personThumbnail(id: String) async throws -> Data {
        let (data, response) = try await session.data(for: request("people/\(id)/thumbnail"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    /// One page of assets for a person via metadata search with a personIds filter.
    func assets(forPerson personId: String, page: Int, size: Int) async throws -> AssetPage {
        return try await searchPage([
            "personIds": [personId],
            "withExif": true,
            "visibility": "timeline",   // v3 defaults to any visibility; keep archived/hidden out
        ], page: page, size: size)
    }

    // MARK: - Places

    /// GET /api/search/suggestions?type=country — all unique country name strings.
    func countries() async throws -> [String] {
        let (data, _) = try await URLSession.shared.data(
            for: request("search/suggestions?type=country"))
        return try JSONDecoder().decode([String].self, from: data).sorted()
    }

    /// GET /api/search/suggestions?type=city&country={name} — unique city names for a country.
    func cities(inCountry country: String) async throws -> [String] {
        let encoded = country.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? country
        let (data, _) = try await URLSession.shared.data(
            for: request("search/suggestions?type=city&country=\(encoded)"))
        return try JSONDecoder().decode([String].self, from: data).sorted()
    }

    /// One page from POST /api/search/metadata filtered by city + country.
    func assets(inCity city: String, country: String,
                page: Int, size: Int) async throws -> AssetPage {
        return try await searchPage([
            "city": city,
            "country": country,
            "withExif": true,
            "visibility": "timeline",   // v3 defaults to any visibility; keep archived/hidden out
        ], page: page, size: size)
    }

    /// GET /api/search/cities — one recent Asset per city, carrying the city/country
    /// in its EXIF; the Asset doubles as the city's cover image.
    func citiesWithCover() async throws -> [ImmichAsset] {
        let (data, response) = try await session.data(for: request("search/cities"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode([ImmichAsset].self, from: data)
    }

    // MARK: - Private helpers

    /// `ordered: false` for endpoints that rank results themselves (smart search).
    private func searchPage(_ baseBody: [String: Any],
                            page: Int, size: Int,
                            path: String = "search/metadata",
                            ordered: Bool = true,
                            withDeleted: Bool = false) async throws -> AssetPage {
        guard page >= 1, (1...1000).contains(size) else {
            throw URLError(.badURL)
        }

        var req = request(path)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = baseBody
        if ordered { body["order"] = "desc" }
        body["size"] = size
        body["page"] = page
        body["withDeleted"] = withDeleted
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let startedAt = Date()
        let (data, response) = try await URLSession.shared.data(for: req)
        let responseAt = Date()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }

        let resp = try JSONDecoder().decode(ImmichSearchResponse.self, from: data)
        let completedAt = Date()
        fpLog.debug(
            "searchPage page=\(page, privacy: .public) size=\(size, privacy: .public) bytes=\(data.count, privacy: .public) networkMs=\(responseAt.timeIntervalSince(startedAt) * 1000, format: .fixed(precision: 1), privacy: .public) decodeMs=\(completedAt.timeIntervalSince(responseAt) * 1000, format: .fixed(precision: 1), privacy: .public)"
        )
        let nextPage: Int?
        if let rawNextPage = resp.assets.nextPage {
            guard let parsedNextPage = Int(rawNextPage), parsedNextPage > page else {
                throw URLError(.badServerResponse)
            }
            nextPage = parsedNextPage
        } else {
            nextPage = nil
        }
        return AssetPage(assets: resp.assets.items, nextPage: nextPage,
                         total: resp.assets.total)
    }

    /// Half-open interval [month start, next month start) as ISO strings.
    static func monthRange(_ month: String) -> (after: String, before: String) {
        let parts = month.split(separator: "-")
        let y = Int(parts.first ?? "") ?? 1970
        let m = Int(parts.count > 1 ? parts[1] : "") ?? 1
        let after = String(format: "%04d-%02d-01T00:00:00.000Z", y, m)
        let (ny, nm) = (m >= 12) ? (y + 1, 1) : (y, m + 1)
        let before = String(format: "%04d-%02d-01T00:00:00.000Z", ny, nm)
        return (after, before)
    }
}
