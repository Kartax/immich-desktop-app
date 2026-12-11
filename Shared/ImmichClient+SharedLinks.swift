import Foundation

/// A public link to an album or to chosen Assets (GET /shared-links).
struct ImmichSharedLink: Decodable, Identifiable {
    let id: String
    let key: String
    let type: String              // ALBUM | INDIVIDUAL
    var description: String? = nil
    var createdAt: String? = nil
    var expiresAt: String? = nil
    var slug: String? = nil
    /// Set when the link needs a password; the value itself is not shown.
    var password: String? = nil
    var allowDownload: Bool = true
    var showMetadata: Bool = true
    var assets: [ImmichAsset] = []
    var album: ImmichAlbum? = nil

    var hasPassword: Bool { !(password ?? "").isEmpty }

    var title: String {
        if let description, !description.isEmpty { return description }
        if let album { return album.albumName }
        return assets.count == 1 ? assets[0].originalFileName : "\(assets.count) photos"
    }

    /// The Asset whose thumbnail stands for the link.
    var coverAssetID: String? { album?.albumThumbnailAssetId ?? assets.first?.id }

    var expiry: Date? { expiresAt.flatMap(ImmichSharedLink.parseDate) }

    func isExpired(now: Date = Date()) -> Bool { expiry.map { $0 <= now } ?? false }

    /// The page anyone with the link opens: /s/<slug> for a custom slug, else /share/<key>.
    func url(webBase: URL) -> URL {
        if let slug, !slug.isEmpty { return webBase.appendingPathComponent("s").appendingPathComponent(slug) }
        return webBase.appendingPathComponent("share").appendingPathComponent(key)
    }

    static func parseDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

struct SharedLinkOptions: Equatable {
    var description = ""
    var password = ""
    var expiresAt: Date?
    var allowDownload = true
    var showMetadata = true
}

enum SharedLinkTarget: Equatable {
    case album(id: String)
    case assets(ids: [String])
}

extension ImmichClient {
    func sharedLinks() async throws -> [ImmichSharedLink] {
        let (data, response) = try await session.data(for: request("shared-links"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([ImmichSharedLink].self, from: data)
    }

    func createSharedLink(for target: SharedLinkTarget, options: SharedLinkOptions) async throws -> ImmichSharedLink {
        let data = try await sendReportingErrors(
            "shared-links", method: "POST",
            body: try JSONSerialization.data(withJSONObject: Self.sharedLinkBody(for: target, options: options)))
        return try JSONDecoder().decode(ImmichSharedLink.self, from: data)
    }

    func deleteSharedLink(id: String) async throws {
        try await sendReportingErrors("shared-links/\(id)", method: "DELETE", body: nil)
    }

    /// Where shared pages live: the server's External Domain setting when set,
    /// otherwise the server address the app connects to.
    func sharedLinkWebBase() async -> URL {
        struct Config: Decodable { let externalDomain: String? }
        let fallback = baseURL.deletingLastPathComponent()
        guard let (data, _) = try? await session.data(for: request("server/config")),
              let domain = (try? JSONDecoder().decode(Config.self, from: data))?.externalDomain?
                .trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
              !domain.isEmpty, let url = URL(string: domain), url.scheme != nil else { return fallback }
        return url
    }

    static func sharedLinkBody(for target: SharedLinkTarget, options: SharedLinkOptions) -> [String: Any] {
        var body: [String: Any] = ["allowDownload": options.allowDownload,
                                   "showMetadata": options.showMetadata]
        switch target {
        case .album(let id):
            body["type"] = "ALBUM"
            body["albumId"] = id
        case .assets(let ids):
            body["type"] = "INDIVIDUAL"
            body["assetIds"] = ids
        }
        let description = options.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty { body["description"] = description }
        if !options.password.isEmpty { body["password"] = options.password }
        if let expiresAt = options.expiresAt {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            body["expiresAt"] = formatter.string(from: expiresAt)
        }
        return body
    }
}
