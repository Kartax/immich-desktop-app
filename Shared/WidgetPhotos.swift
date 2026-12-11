import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Chooses and prepares the photos the desktop widget shows. Shared by the widget
/// extension (which fetches) and the app (which opens a tapped photo).
enum WidgetPhotos {
    enum Source: String, CaseIterable {
        case memories, favorites, recent
    }

    struct Pick: Equatable {
        let assetID: String
        let title: String?
        let subtitle: String?
    }

    static let urlScheme = "immichdesktop"

    static func url(forAsset id: String) -> URL {
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = "asset"
        components.path = "/" + id
        return components.url!
    }

    static func assetID(from url: URL) -> String? {
        guard url.scheme == urlScheme, url.host == "asset" else { return nil }
        let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return id.isEmpty || id.contains("/") ? nil : id
    }

    /// Photos from the newest memory day that is not in the future, "3 years ago"
    /// style titles for on-this-day memories. Videos are skipped.
    static func memoryPicks(_ memories: [ImmichMemory], now: Date = Date(),
                            calendar: Calendar = .current) -> [Pick] {
        let dated = memories.compactMap { memory -> (ImmichMemory, Date)? in
            guard let date = parseDate(memory.memoryAt), date <= now.addingTimeInterval(86_400) else { return nil }
            return (memory, date)
        }
        guard let newest = dated.map(\.1).max() else { return [] }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let day = dated.filter { utc.isDate($0.1, inSameDayAs: newest) }
        var picks: [Pick] = []
        var seen = Set<String>()
        for (memory, _) in day {
            let title = memory.data?.year.map { year -> String in
                let years = calendar.component(.year, from: now) - year
                return years == 1 ? "1 year ago" : "\(years) years ago"
            }
            for asset in memory.assets where asset.type == "IMAGE" && seen.insert(asset.id).inserted {
                picks.append(Pick(assetID: asset.id, title: title, subtitle: subtitle(for: asset)))
            }
        }
        return picks
    }

    static func picks(from assets: [ImmichAsset]) -> [Pick] {
        var seen = Set<String>()
        return assets.filter { $0.type == "IMAGE" && seen.insert($0.id).inserted }
            .map { Pick(assetID: $0.id, title: nil, subtitle: subtitle(for: $0)) }
    }

    /// "Dec 10, 2023 · Orem", from the wall-clock capture time.
    static func subtitle(for asset: ImmichAsset) -> String? {
        var utc = Date.FormatStyle(date: .abbreviated, time: .omitted)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let date = (asset.localDateTime ?? asset.fileCreatedAt).flatMap(parseDate)?.formatted(utc)
        let city = asset.exifInfo?.city.flatMap { $0.isEmpty ? nil : $0 }
        let parts = [date, city].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Up to `count` picks spread over the pool, starting at an offset that changes
    /// every day so the widget doesn't open on the same photo each morning.
    static func rotation(_ pool: [Pick], count: Int, now: Date = Date()) -> [Pick] {
        guard !pool.isEmpty, count > 0 else { return [] }
        let day = Int(now.timeIntervalSince1970 / 86_400)
        let start = day % pool.count
        return (0..<min(count, pool.count)).map { pool[(start + $0) % pool.count] }
    }

    /// A JPEG no larger than `maxPixel` on its longest edge, turned upright. Widgets
    /// have a small memory budget, so full previews are never kept.
    static func downscaledJPEG(_ data: Data, maxPixel: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private static func parseDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
