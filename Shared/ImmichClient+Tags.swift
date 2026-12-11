import Foundation

/// Immich tags (v1.135+): a flat list whose `value` paths form a tree.
extension ImmichClient {
    func tags() async throws -> [ImmichTag] {
        let (data, response) = try await session.data(for: request("tags"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([ImmichTag].self, from: data)
    }

    /// Creates the tag at `path` ("Trips/Utah") and any missing parents, or returns
    /// the one that exists.
    func upsertTag(path: String) async throws -> ImmichTag {
        var req = request("tags")
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["tags": [path]])
        let (data, response) = try await session.data(for: req)
        guard let code = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else {
            throw URLError(.badServerResponse)
        }
        let tags = try JSONDecoder().decode([ImmichTag].self, from: data)
        guard let tag = tags.first(where: { $0.value == path }) ?? tags.last else {
            throw URLError(.cannotParseResponse)
        }
        return tag
    }

    func tagAssets(ids: [String], tagID: String) async throws {
        try await send("tags/\(tagID)/assets", method: "PUT", body: ["ids": ids])
    }

    func untagAssets(ids: [String], tagID: String) async throws {
        try await send("tags/\(tagID)/assets", method: "DELETE", body: ["ids": ids])
    }

    /// Deletes the tag and its child tags; the Assets stay.
    func deleteTag(id: String) async throws {
        try await send("tags/\(id)", method: "DELETE", body: nil)
    }

    func assets(withTag tagID: String, page: Int, size: Int) async throws -> AssetPage {
        try await search(query: nil, filters: ["tagIds": [tagID]], page: page, size: size)
    }
}
