import Foundation

/// The calls only bulk import makes. Asset updates changed verb between Immich
/// versions (PUT before v4, PATCH after), so each call tries the verb that last
/// worked and falls back to the other on 404/405.
extension ImmichClient {
    struct AssetExif {
        var latitude: Double?
        var longitude: Double?
        var dateTimeOriginal: String?
        var description: String?
    }

    private func status(of method: String, path: String, body: [String: Any]) async throws -> Int {
        var req = URLRequest(url: URL(string: baseURL.absoluteString + "/" + path)!)
        req.httpMethod = method
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await session.data(for: req)
        guard let code = (response as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        return code
    }

    private func update(path: String, body: [String: Any], preferred: String) async throws -> String {
        var method = preferred
        for attempt in 0..<2 {
            let code = try await status(of: method, path: path, body: body)
            if (200...299).contains(code) { return method }
            guard attempt == 0, code == 404 || code == 405 else {
                throw AssetUploadError.rejected(code, code == 401 || code == 403
                    ? "Check the API key's asset.update permission." : "The server rejected the update.")
            }
            method = method == "PUT" ? "PATCH" : "PUT"
        }
        throw URLError(.badServerResponse)
    }

    /// Updates the same fields on many assets (`isFavorite`, `visibility`, ...).
    /// Returns the verb that worked.
    func bulkUpdateAssets(ids: [String], fields: [String: Any], preferredMethod: String) async throws -> String {
        var body = fields
        body["ids"] = ids
        return try await update(path: "assets", body: body, preferred: preferredMethod)
    }

    /// Updates one asset (`latitude`, `longitude`, `dateTimeOriginal`, `description`).
    func updateAsset(id: String, fields: [String: Any], preferredMethod: String) async throws -> String {
        try await update(path: "assets/\(id)", body: fields, preferred: preferredMethod)
    }

    /// The asset's extracted EXIF, or nil while the server has not extracted any yet.
    func exif(ofAsset id: String) async throws -> AssetExif? {
        var req = URLRequest(url: URL(string: baseURL.absoluteString + "/assets/" + id)!)
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: req)
        guard let code = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else {
            throw URLError(.badServerResponse)
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exif = root["exifInfo"] as? [String: Any] else { return nil }
        let text = (exif["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AssetExif(latitude: exif["latitude"] as? Double, longitude: exif["longitude"] as? Double,
                         dateTimeOriginal: exif["dateTimeOriginal"] as? String,
                         description: (text?.isEmpty == false) ? text : nil)
    }

    /// Permissions of the current key, or nil when the server will not say (the key
    /// then needs `apiKey.read`).
    func ownPermissions() async -> Set<String>? {
        var req = URLRequest(url: URL(string: baseURL.absoluteString + "/api-keys/me")!)
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["permissions"] as? [String] else { return nil }
        return Set(list)
    }
}
