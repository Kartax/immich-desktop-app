import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The Immich library as MCP tools. Each call reads the app's current settings, so a
/// change of server, key or the "Let AI tools change my library" switch applies at once.
enum ImmichTools {
    static let instructions = """
        Tools for the user's Immich photo and video library, through the Immich Desktop app.
        Find photos with search_photos (natural-language query and/or filters), look at them
        with view_photos, read metadata with get_photo_details, and copy originals to disk with
        export_originals for editing or analysis. Use list_people, list_albums and list_places
        to learn the names that filters accept. Tools that change the library work only when
        the user has turned on "Let AI tools change my library" in Immich Desktop Settings;
        nothing here can delete photos.
        """

    static func all() -> [MCPTool] { readTools + writeTools }

    // MARK: - Shared helpers

    static func connect() throws -> ImmichClient {
        guard let client = ImmichClient() else {
            throw MCPToolError("Immich Desktop is not connected to a server. Open Immich Desktop and enter the server URL and API key in Settings.")
        }
        return client
    }

    static func requireChangesAllowed() throws {
        guard AppConfig.allowAIChanges else {
            throw MCPToolError("Changing the library is turned off. The user can allow it in Immich Desktop Settings with \"Let AI tools change my library\".")
        }
    }

    static func json(_ value: Any) -> MCPContent {
        let data = (try? JSONSerialization.data(withJSONObject: value,
                                                options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return .text(String(decoding: data, as: UTF8.self))
    }

    static func schema(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return schema
    }

    static let idList: [String: Any] = ["type": "array", "items": ["type": "string"]]

    static func summary(_ asset: ImmichAsset, detailed: Bool = false) -> [String: Any] {
        var item: [String: Any] = [
            "id": asset.id,
            "file": asset.originalFileName,
            "type": asset.type.lowercased(),
        ]
        if let taken = asset.exifInfo?.dateTimeOriginal ?? asset.localDateTime ?? asset.fileCreatedAt {
            item["taken"] = taken
        }
        let place = [asset.exifInfo?.city, asset.exifInfo?.state, asset.exifInfo?.country]
            .compactMap { $0 }.filter { !$0.isEmpty }
        if !place.isEmpty { item["place"] = place.joined(separator: ", ") }
        if asset.isFavorite == true { item["favorite"] = true }
        if asset.visibility == "archive" { item["archived"] = true }
        if let text = asset.exifInfo?.description, !text.isEmpty { item["description"] = text }
        let names = (asset.people ?? []).compactMap(\.name).filter { !$0.isEmpty }
        if !names.isEmpty { item["people"] = names }
        guard detailed else { return item }
        if let exif = asset.exifInfo {
            let camera = [exif.make, exif.model].compactMap { $0 }.joined(separator: " ")
            if !camera.isEmpty { item["camera"] = camera }
            if let lens = exif.lensModel { item["lens"] = lens }
            var settings: [String] = []
            if let f = exif.fNumber { settings.append("f/\(f)") }
            if let t = exif.exposureTime { settings.append("\(t)s") }
            if let iso = exif.iso { settings.append("ISO \(Int(iso))") }
            if let mm = exif.focalLength { settings.append("\(mm)mm") }
            if !settings.isEmpty { item["exposure"] = settings.joined(separator: " ") }
            if let lat = exif.latitude, let lon = exif.longitude { item["gps"] = ["lat": lat, "lon": lon] }
            if let tz = exif.timeZone { item["time_zone"] = tz }
            if let bytes = exif.fileSizeInByte { item["bytes"] = bytes }
        }
        if let w = asset.width ?? asset.exifInfo?.exifImageWidth,
           let h = asset.height ?? asset.exifInfo?.exifImageHeight {
            item["pixels"] = "\(Int(w))x\(Int(h))"
        }
        if asset.livePhotoVideoId != nil { item["live_photo"] = true }
        return item
    }

    /// "2023-05-01" becomes the start of that day in UTC; full timestamps pass through.
    static func isoDate(_ text: String) throws -> String {
        if text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            return text + "T00:00:00.000Z"
        }
        guard ISO8601DateFormatter().date(from: text) != nil
                || text.range(of: #"^\d{4}-\d{2}-\d{2}T"#, options: .regularExpression) != nil else {
            throw MCPToolError("Dates must be YYYY-MM-DD or ISO 8601, got \"\(text)\".")
        }
        return text
    }

    static func personIDs(_ names: [String], client: ImmichClient) async throws -> [String] {
        guard !names.isEmpty else { return [] }
        let people = try await client.people()
        return try names.map { name in
            let wanted = name.lowercased()
            if let match = people.first(where: { $0.id == name || ($0.name ?? "").lowercased() == wanted })
                ?? people.first(where: { ($0.name ?? "").lowercased().hasPrefix(wanted) }) {
                return match.id
            }
            throw MCPToolError("No person named \"\(name)\". Use list_people for the names Immich knows.")
        }
    }

    static func album(_ nameOrID: String, client: ImmichClient) async throws -> ImmichAlbum {
        let albums = try await client.albums()
        let wanted = nameOrID.lowercased()
        if let match = albums.first(where: { $0.id == nameOrID || $0.albumName.lowercased() == wanted }) {
            return match
        }
        throw MCPToolError("No album named \"\(nameOrID)\". Use list_albums for the album names.")
    }

    /// Re-encodes an image so its long edge is at most `maxPixels`; keeps tool results
    /// small enough for clients that cap message size. Nil when the data is not an image.
    static func downscaledJPEG(_ data: Data, maxPixels: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    static func imageMimeType(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.count >= 12, bytes[0...3] == [0x52, 0x49, 0x46, 0x46], bytes[8...11] == [0x57, 0x45, 0x42, 0x50] {
            return "image/webp"
        }
        return "image/jpeg"
    }

    // MARK: - Read tools

    static let readTools: [MCPTool] = [
        MCPTool(
            name: "search_photos",
            description: """
                Search the library. `query` is a natural-language description matched by Immich's \
                CLIP smart search ("dog on a beach at sunset"); without it, results are filtered and \
                newest first. Filters combine with AND. Returns ids for view_photos, get_photo_details \
                and export_originals.
                """,
            inputSchema: schema([
                "query": ["type": "string", "description": "What the photo shows, in plain words."],
                "people": ["type": "array", "items": ["type": "string"],
                           "description": "Person names (from list_people); all must appear."],
                "album": ["type": "string", "description": "Album name or id."],
                "city": ["type": "string"],
                "country": ["type": "string"],
                "taken_after": ["type": "string", "description": "YYYY-MM-DD or ISO 8601."],
                "taken_before": ["type": "string", "description": "YYYY-MM-DD or ISO 8601."],
                "type": ["type": "string", "enum": ["photo", "video"]],
                "favorites_only": ["type": "boolean"],
                "archived_only": ["type": "boolean", "description": "Search the archive instead of the timeline."],
                "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 25],
                "page": ["type": "integer", "minimum": 1, "default": 1],
            ]),
            readOnly: true,
            run: { args in
                let client = try connect()
                var filters: [String: Any] = [:]
                let people = try await personIDs(args.strings("people"), client: client)
                if !people.isEmpty { filters["personIds"] = people }
                if let album = args.string("album") {
                    filters["albumIds"] = [try await ImmichTools.album(album, client: client).id]
                }
                if let city = args.string("city") { filters["city"] = city }
                if let country = args.string("country") { filters["country"] = country }
                if let after = args.string("taken_after") { filters["takenAfter"] = try isoDate(after) }
                if let before = args.string("taken_before") { filters["takenBefore"] = try isoDate(before) }
                switch args.string("type")?.lowercased() {
                case "photo", "image": filters["type"] = "IMAGE"
                case "video": filters["type"] = "VIDEO"
                default: break
                }
                if args.bool("favorites_only") == true { filters["isFavorite"] = true }
                if args.bool("archived_only") == true { filters["visibility"] = "archive" }
                let limit = min(max(args.int("limit") ?? 25, 1), 100)
                let page = max(args.int("page") ?? 1, 1)
                let result = try await client.search(query: args.string("query"), filters: filters,
                                                     page: page, size: limit)
                var reply: [String: Any] = ["results": result.assets.map { summary($0) }]
                if let total = result.total { reply["total"] = total }
                if let next = result.nextPage { reply["next_page"] = next }
                return [json(reply)]
            }),
        MCPTool(
            name: "get_photo_details",
            description: "Full metadata for up to 20 photos or videos: date, place, GPS, camera and exposure, people, albums, description.",
            inputSchema: schema(["ids": idList], required: ["ids"]),
            readOnly: true,
            run: { args in
                let client = try connect()
                let ids = try args.requiredStrings("ids", max: 20)
                let assets = try await client.assets(ids: ids)
                var details: [[String: Any]] = []
                for asset in assets {
                    var item = summary(asset, detailed: true)
                    if let albums = try? await client.albums(containing: asset.id), !albums.isEmpty {
                        item["albums"] = albums.map(\.albumName)
                    }
                    details.append(item)
                }
                let missing = Set(ids).subtracting(assets.map(\.id))
                var reply: [String: Any] = ["photos": details]
                if !missing.isEmpty { reply["not_found"] = missing.sorted() }
                return [json(reply)]
            }),
        MCPTool(
            name: "view_photos",
            description: "Show up to 8 photos as images so you can see them. Videos show their poster frame. `size` preview (default, up to 1024px) or thumbnail (up to 384px, cheaper).",
            inputSchema: schema([
                "ids": idList,
                "size": ["type": "string", "enum": ["preview", "thumbnail"], "default": "preview"],
            ], required: ["ids"]),
            readOnly: true,
            run: { args in
                let client = try connect()
                let ids = try args.requiredStrings("ids", max: 8)
                let size: ImmichClient.ThumbnailSize = args.string("size") == "thumbnail" ? .thumbnail : .preview
                var content: [MCPContent] = []
                for id in ids {
                    do {
                        let data = try await client.thumbnail(id: id, size: size)
                        guard !data.isEmpty, data.first != UInt8(ascii: "{") else {
                            content.append(.text("\(id): no image available"))
                            continue
                        }
                        content.append(.text(id))
                        if let small = downscaledJPEG(data, maxPixels: size == .preview ? 1024 : 384) {
                            content.append(.image(small, mimeType: "image/jpeg"))
                        } else {
                            content.append(.image(data, mimeType: imageMimeType(data)))
                        }
                    } catch {
                        content.append(.text("\(id): \(error.localizedDescription)"))
                    }
                }
                return content
            }),
        MCPTool(
            name: "list_albums",
            description: "All albums with their ids and photo counts.",
            inputSchema: schema([:]),
            readOnly: true,
            run: { _ in
                let albums = try await connect().albums()
                    .sorted { $0.albumName.localizedCaseInsensitiveCompare($1.albumName) == .orderedAscending }
                return [json(albums.map { ["id": $0.id, "name": $0.albumName, "count": $0.assetCount ?? 0] })]
            }),
        MCPTool(
            name: "list_people",
            description: "Named people recognized by Immich, with their ids.",
            inputSchema: schema([:]),
            readOnly: true,
            run: { _ in
                let people = try await connect().people()
                    .sorted { ($0.numberOfAssets ?? 0) > ($1.numberOfAssets ?? 0) }
                return [json(people.map { person -> [String: Any] in
                    var item: [String: Any] = ["id": person.id, "name": person.name ?? ""]
                    if let count = person.numberOfAssets { item["count"] = count }
                    return item
                })]
            }),
        MCPTool(
            name: "list_places",
            description: "Cities and countries where photos were taken, from GPS data.",
            inputSchema: schema([:]),
            readOnly: true,
            run: { _ in
                let places = try await connect().citiesWithCover().compactMap { asset -> [String: String]? in
                    guard let city = asset.exifInfo?.city else { return nil }
                    return ["city": city, "country": asset.exifInfo?.country ?? ""]
                }
                return [json(places.sorted { ($0["country"]!, $0["city"]!) < ($1["country"]!, $1["city"]!) })]
            }),
        MCPTool(
            name: "memories",
            description: "Today's \"On this day\" memories: photos from this date in earlier years.",
            inputSchema: schema([:]),
            readOnly: true,
            run: { _ in
                let memories = try await connect().memories()
                return [json(memories.map { memory -> [String: Any] in
                    var item: [String: Any] = ["date": memory.memoryAt, "count": memory.assets.count,
                                               "ids": memory.assets.prefix(25).map(\.id)]
                    if let year = memory.data?.year { item["year"] = year }
                    return item
                })]
            }),
        MCPTool(
            name: "library_overview",
            description: "How many photos and videos the library has, per year, and the date range.",
            inputSchema: schema([:]),
            readOnly: true,
            run: { _ in
                let buckets = try await connect().monthBuckets()
                var perYear: [String: Int] = [:]
                for bucket in buckets { perYear[String(bucket.timeBucket.prefix(4)), default: 0] += bucket.count }
                let months = buckets.map { String($0.timeBucket.prefix(7)) }.sorted()
                var reply: [String: Any] = ["total": buckets.reduce(0) { $0 + $1.count }, "per_year": perYear]
                if let first = months.first, let last = months.last { reply["from"] = first; reply["to"] = last }
                return [json(reply)]
            }),
        MCPTool(
            name: "export_originals",
            description: """
                Download the original files (full resolution, with metadata) of up to 50 photos or \
                videos to a folder on this Mac and return their paths, for editing or analysis with \
                other tools. Default folder: ~/Downloads/Immich Export. Existing files are not overwritten.
                """,
            inputSchema: schema([
                "ids": idList,
                "folder": ["type": "string", "description": "Absolute path or ~/…; created if missing."],
            ], required: ["ids"]),
            readOnly: true,
            run: { args in
                let client = try connect()
                let ids = try args.requiredStrings("ids", max: 50)
                let path = (args.string("folder") ?? "~/Downloads/Immich Export") as NSString
                let folder = URL(fileURLWithPath: path.expandingTildeInPath, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var exported: [[String: Any]] = []
                var failed: [[String: String]] = []
                for id in ids {
                    do {
                        let asset = try await client.asset(id: id)
                        let destination = uniqueURL(in: folder, name: asset.originalFileName)
                        _ = try await client.downloadOriginal(id: id, to: destination)
                        exported.append(["id": id, "path": destination.path])
                    } catch {
                        failed.append(["id": id, "error": error.localizedDescription])
                    }
                }
                var reply: [String: Any] = ["exported": exported]
                if !failed.isEmpty { reply["failed"] = failed }
                return [json(reply)]
            }),
    ]

    static func uniqueURL(in folder: URL, name: String) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "_")
        var candidate = folder.appendingPathComponent(safe)
        let base = (safe as NSString).deletingPathExtension
        let ext = (safe as NSString).pathExtension
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }

    // MARK: - Write tools (need "Let AI tools change my library")

    static let writeTools: [MCPTool] = [
        MCPTool(
            name: "set_favorite",
            description: "Mark up to 500 photos as favorites, or remove them from favorites.",
            inputSchema: schema(["ids": idList, "favorite": ["type": "boolean"]], required: ["ids", "favorite"]),
            readOnly: false,
            run: { args in
                try requireChangesAllowed()
                let ids = try args.requiredStrings("ids", max: 500)
                guard let favorite = args.bool("favorite") else { throw MCPToolError("Missing \"favorite\".") }
                try await connect().updateAssets(ids: ids, isFavorite: favorite)
                return [.text("\(favorite ? "Favorited" : "Unfavorited") \(ids.count) item(s).")]
            }),
        MCPTool(
            name: "set_archived",
            description: "Move up to 500 photos to the archive (hidden from the timeline, still searchable), or back to the timeline.",
            inputSchema: schema(["ids": idList, "archived": ["type": "boolean"]], required: ["ids", "archived"]),
            readOnly: false,
            run: { args in
                try requireChangesAllowed()
                let ids = try args.requiredStrings("ids", max: 500)
                guard let archived = args.bool("archived") else { throw MCPToolError("Missing \"archived\".") }
                try await connect().updateAssets(ids: ids, visibility: archived ? "archive" : "timeline")
                return [.text("\(archived ? "Archived" : "Unarchived") \(ids.count) item(s).")]
            }),
        MCPTool(
            name: "create_album",
            description: "Create an album, optionally with photos in it. Returns its id.",
            inputSchema: schema(["name": ["type": "string"], "ids": idList], required: ["name"]),
            readOnly: false,
            run: { args in
                try requireChangesAllowed()
                let name = try args.requiredString("name")
                let ids = args.strings("ids")
                let album = try await connect().createAlbum(name: name, assetIDs: ids)
                return [json(["id": album.id, "name": album.albumName, "count": ids.count])]
            }),
        MCPTool(
            name: "add_to_album",
            description: "Add up to 500 photos to an album (by name or id).",
            inputSchema: schema(["album": ["type": "string"], "ids": idList], required: ["album", "ids"]),
            readOnly: false,
            run: { args in
                try requireChangesAllowed()
                let client = try connect()
                let album = try await ImmichTools.album(try args.requiredString("album"), client: client)
                let ids = try args.requiredStrings("ids", max: 500)
                try await client.addAssets(ids: ids, toAlbum: album.id)
                return [.text("Added \(ids.count) item(s) to \"\(album.albumName)\".")]
            }),
        MCPTool(
            name: "remove_from_album",
            description: "Remove up to 500 photos from an album. The photos stay in the library.",
            inputSchema: schema(["album": ["type": "string"], "ids": idList], required: ["album", "ids"]),
            readOnly: false,
            run: { args in
                try requireChangesAllowed()
                let client = try connect()
                let album = try await ImmichTools.album(try args.requiredString("album"), client: client)
                let ids = try args.requiredStrings("ids", max: 500)
                try await client.removeAssets(ids: ids, fromAlbum: album.id)
                return [.text("Removed \(ids.count) item(s) from \"\(album.albumName)\".")]
            }),
        MCPTool(
            name: "update_photo",
            description: """
                Change one photo's description, capture date, or location. `taken_at` is ISO 8601 \
                with the UTC offset where it was taken (2021-07-04T18:30:00-06:00). Latitude and \
                longitude go together. Omitted fields are left as they are.
                """,
            inputSchema: schema([
                "id": ["type": "string"],
                "description": ["type": "string"],
                "taken_at": ["type": "string"],
                "latitude": ["type": "number"],
                "longitude": ["type": "number"],
            ], required: ["id"]),
            readOnly: false,
            run: { args in
                try requireChangesAllowed()
                let id = try args.requiredString("id")
                let latitude = args.double("latitude"), longitude = args.double("longitude")
                guard (latitude == nil) == (longitude == nil) else {
                    throw MCPToolError("Give latitude and longitude together.")
                }
                let description = args.values["description"] as? String
                let takenAt = args.string("taken_at")
                guard description != nil || takenAt != nil || latitude != nil else {
                    throw MCPToolError("Nothing to change: give description, taken_at, or latitude and longitude.")
                }
                if let takenAt, ISO8601DateFormatter().date(from: takenAt) == nil {
                    throw MCPToolError("taken_at must be ISO 8601 with an offset, e.g. 2021-07-04T18:30:00-06:00.")
                }
                try await connect().updateAsset(id: id, dateTimeOriginal: takenAt,
                                               latitude: latitude, longitude: longitude,
                                               description: description)
                return [.text("Updated \(id).")]
            }),
        MCPTool(
            name: "upload_files",
            description: """
                Upload up to 50 photo or video files from this Mac to Immich, optionally into an \
                album. Files already in the library are not uploaded twice. Returns the ids.
                """,
            inputSchema: schema([
                "paths": ["type": "array", "items": ["type": "string"], "description": "Absolute paths or ~/…"],
                "album": ["type": "string", "description": "Album name or id to add them to."],
            ], required: ["paths"]),
            readOnly: false,
            run: { args in
                try requireChangesAllowed()
                let client = try connect()
                let paths = try args.requiredStrings("paths", max: 50)
                let album = try await args.string("album").asyncMap { try await ImmichTools.album($0, client: client) }
                var uploaded: [[String: Any]] = []
                var failed: [[String: String]] = []
                for path in paths {
                    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                    do {
                        let result = try await client.uploadFile(at: url)
                        uploaded.append(["path": url.path, "id": result.asset.id,
                                         "already_in_library": result.alreadyExisted])
                    } catch {
                        failed.append(["path": url.path, "error": error.localizedDescription])
                    }
                }
                if let album, !uploaded.isEmpty {
                    try await client.addAssets(ids: uploaded.compactMap { $0["id"] as? String }, toAlbum: album.id)
                }
                var reply: [String: Any] = ["uploaded": uploaded]
                if !failed.isEmpty { reply["failed"] = failed }
                if let album { reply["album"] = album.albumName }
                return [json(reply)]
            }),
    ]
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let value = self else { return nil }
        return try await transform(value)
    }
}
