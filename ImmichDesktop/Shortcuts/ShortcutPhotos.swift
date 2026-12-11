import Foundation

/// The Shortcuts actions' work, kept free of App Intents types so it can be tested.
enum ShortcutPhotos {
    enum MediaKind: String {
        case any, photo, video
    }

    struct SearchRequest {
        var text: String?
        var albumID: String?
        var mediaKind: MediaKind = .any
        var favoritesOnly = false
        var takenAfter: Date?
        var takenBefore: Date?
        var limit = 20

        static let maximumLimit = 1000

        var clampedLimit: Int { min(max(limit, 1), Self.maximumLimit) }

        var trimmedText: String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }

        /// Body fields for POST /search/metadata or /search/smart.
        var filters: [String: Any] {
            var filters: [String: Any] = [:]
            if let albumID { filters["albumIds"] = [albumID] }
            switch mediaKind {
            case .any: break
            case .photo: filters["type"] = "IMAGE"
            case .video: filters["type"] = "VIDEO"
            }
            if favoritesOnly { filters["isFavorite"] = true }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let takenAfter { filters["takenAfter"] = formatter.string(from: takenAfter) }
            if let takenBefore { filters["takenBefore"] = formatter.string(from: takenBefore) }
            return filters
        }
    }

    typealias PageFetch = (_ request: SearchRequest, _ page: Int, _ size: Int) async throws -> ImmichClient.AssetPage

    /// Collects up to `limit` Assets, newest first (best match first for text),
    /// reading as many pages as needed and dropping repeats between pages.
    static func find(_ request: SearchRequest, fetch: PageFetch) async throws -> [ImmichAsset] {
        let limit = request.clampedLimit
        let size = min(limit, 1000)
        var found: [ImmichAsset] = []
        var seen = Set<String>()
        var page: Int? = 1
        while let current = page, found.count < limit {
            try Task.checkCancellation()
            let result = try await fetch(request, current, size)
            for asset in result.assets where seen.insert(asset.id).inserted {
                found.append(asset)
                if found.count == limit { break }
            }
            page = result.assets.isEmpty ? nil : result.nextPage
        }
        return found
    }

    static func find(_ request: SearchRequest, client: ImmichClient) async throws -> [ImmichAsset] {
        try await find(request) { request, page, size in
            try await client.search(query: request.trimmedText, filters: request.filters,
                                    page: page, size: size)
        }
    }

    /// Where files handed to Shortcuts are written. Files from earlier runs are
    /// removed after an hour; Shortcuts copies what it keeps.
    static func outputDirectory(root: URL = FileManager.default.temporaryDirectory,
                                now: Date = Date()) throws -> URL {
        let base = root.appendingPathComponent("ImmichShortcutFiles", isDirectory: true)
        let fileManager = FileManager.default
        if let runs = try? fileManager.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.creationDateKey]) {
            for run in runs {
                let created = (try? run.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                if now.timeIntervalSince(created) > 3600 { try? fileManager.removeItem(at: run) }
            }
        }
        let directory = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Downloads one Asset and applies the export options. Returns the file and the
    /// name to show for it.
    static func exportFile(_ asset: ImmichAsset, options: ExportOptions, into directory: URL,
                           client: ImmichClient) async throws -> (url: URL, fileName: String) {
        let work = directory.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let downloaded = try await client.downloadFile(id: asset.id, edited: options.version == .edited,
                                                       to: work.appendingPathComponent("download"))
        let ext = ExportNaming.downloadedExtension(originalFileName: asset.originalFileName,
                                                   suggestedFilename: downloaded.suggestedFilename)
        let processed = try await ExportProcessor.process(downloaded.url, fileExtension: ext,
                                                          isVideo: asset.type == "VIDEO",
                                                          options: options, workDirectory: work)
        let stem = ExportNaming.stem(for: asset, options: options, index: 0, count: 1)
        let name = ExportNaming.fileName(stem: stem, extension: processed.fileExtension)
        let output = uniqueURL(in: directory, name: name)
        try FileManager.default.moveItem(at: processed.url, to: output)
        return (output, output.lastPathComponent)
    }

    static func uniqueURL(in directory: URL, name: String) -> URL {
        var candidate = directory.appendingPathComponent(name)
        var number = 2
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent(
                ExportNaming.fileName(stem: "\(stem) \(number)", extension: ext))
            number += 1
        }
        return candidate
    }

    /// The moment the photo was taken, as an absolute time for Shortcuts' date fields.
    static func takenDate(_ asset: ImmichAsset) -> Date? {
        for raw in [asset.exifInfo?.dateTimeOriginal, asset.fileCreatedAt] {
            guard let raw, !raw.isEmpty else { continue }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: raw) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }
}
