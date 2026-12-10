import Foundation

/// Mutations used by the Photos library migration: favorites and albums.
extension ImmichClient {
    enum MigrationRequestError: Error, LocalizedError {
        case rejected(Int)
        var errorDescription: String? {
            switch self {
            case .rejected(let code):
                return code == 401 || code == 403
                    ? "Immich rejected the request (HTTP \(code)). Check the API key's permissions."
                    : "Immich rejected the request (HTTP \(code))."
            }
        }
    }

    private func migrationRequest(_ path: String, method: String, body: [String: Any]? = nil) throws -> URLRequest {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    private func migrationData(_ req: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: req)
        guard let code = (response as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        guard (200...299).contains(code) else { throw MigrationRequestError.rejected(code) }
        return data
    }

    /// Permissions of the current API key, or nil when the server cannot report them.
    func keyPermissions() async -> Set<String>? {
        struct Key: Decodable { let permissions: [String] }
        guard let req = try? migrationRequest("api-keys/me", method: "GET"),
              let data = try? await migrationData(req),
              let key = try? JSONDecoder().decode(Key.self, from: data) else { return nil }
        return Set(key.permissions)
    }

    /// `all` grants everything. An unknown permission set (nil) is treated as "try it".
    static func keyHasPermission(_ permission: String, in permissions: Set<String>?) -> Bool {
        guard let permissions else { return true }
        return permissions.contains("all") || permissions.contains(permission)
    }

    /// PUT /assets: bulk favorite flag.
    func updateAssets(ids: [String], isFavorite: Bool) async throws {
        guard !ids.isEmpty else { return }
        _ = try await migrationData(migrationRequest(
            "assets", method: "PUT", body: ["ids": ids, "isFavorite": isFavorite]))
    }

    /// POST /albums
    func createAlbum(name: String, assetIDs: [String] = []) async throws -> ImmichAlbum {
        let data = try await migrationData(migrationRequest(
            "albums", method: "POST", body: ["albumName": name, "assetIds": assetIDs]))
        return try JSONDecoder().decode(ImmichAlbum.self, from: data)
    }

    /// PUT /albums/{id}/assets. Assets already in the album come back as per-id
    /// "duplicate" results inside a 200, which is fine for a resumable migration.
    func addAssets(_ ids: [String], toAlbum albumID: String) async throws {
        guard !ids.isEmpty else { return }
        _ = try await migrationData(migrationRequest(
            "albums/\(albumID)/assets", method: "PUT", body: ["ids": ids]))
    }
}
