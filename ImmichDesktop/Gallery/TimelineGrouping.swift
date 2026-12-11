import Foundation

struct TimelineDay: Identifiable {
    let id: String       // day key "2025-06-09", or "unknown"
    let title: String    // "Mon, Jun 9" / "Mon, Jun 9, 2024"; empty when the date is unknown
    var assets: [ImmichAsset]
}

struct TimelineMonth: Identifiable {
    let id: String       // month key "2025-06", or "unknown"
    let title: String    // "June 2025" / "Unknown Date"
    var days: [TimelineDay]
}

/// Groups newest-first Assets by month, then by day, as they are loaded page by page.
/// Dates use `localDateTime`, the capture time on the photographer's clock, like the
/// Immich web timeline; older cached Assets without it fall back to `fileCreatedAt`.
struct TimelineGrouping {
    private(set) var months: [TimelineMonth] = []
    private var monthIndexByKey: [String: Int] = [:]
    private var dayIndexByKey: [String: Int] = [:]
    private let currentYear: Int

    init(currentYear: Int = Calendar.current.component(.year, from: Date())) {
        self.currentYear = currentYear
    }

    mutating func append(_ asset: ImmichAsset) {
        let day = Self.dayKey(for: asset)
        let month = day.map { String($0.prefix(7)) } ?? "unknown"
        let dayID = day ?? "unknown"
        let m: Int
        if let existing = monthIndexByKey[month] {
            m = existing
        } else {
            m = months.count
            monthIndexByKey[month] = m
            months.append(TimelineMonth(id: month, title: Self.monthTitle(month), days: []))
        }
        // A shifting page can deliver a day again after a newer one; keep it together.
        if let d = dayIndexByKey[dayID] {
            months[m].days[d].assets.append(asset)
        } else {
            dayIndexByKey[dayID] = months[m].days.count
            months[m].days.append(TimelineDay(id: dayID, title: dayTitle(day), assets: [asset]))
        }
    }

    /// "yyyy-MM-dd" of the capture day, or nil when the Asset has no usable date.
    static func dayKey(for asset: ImmichAsset) -> String? {
        guard let date = asset.localDateTime ?? asset.fileCreatedAt, date.count >= 10 else { return nil }
        let key = String(date.prefix(10))
        return dayKeyFormatter.date(from: key) == nil ? nil : key
    }

    func dayTitle(_ key: String?) -> String {
        guard let key, let date = Self.dayKeyFormatter.date(from: key) else { return "" }
        let sameYear = Int(key.prefix(4)) == currentYear
        return (sameYear ? Self.dayTitleFormatter : Self.dayTitleWithYearFormatter).string(from: date)
    }

    static func monthTitle(_ key: String) -> String {
        guard let date = dayKeyFormatter.date(from: key + "-01") else { return "Unknown Date" }
        return monthTitleFormatter.string(from: date)
    }

    // `localDateTime` is wall-clock time serialized as UTC, so every formatter
    // here works in UTC to keep the day the photographer saw.
    private static func formatter(_ format: String, locale: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: locale)
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = format
        return f
    }

    private static let dayKeyFormatter = formatter("yyyy-MM-dd", locale: "en_US_POSIX")
    private static let dayTitleFormatter = formatter("EEE, MMM d", locale: "en_US")
    private static let dayTitleWithYearFormatter = formatter("EEE, MMM d, yyyy", locale: "en_US")
    private static let monthTitleFormatter = formatter("MMMM yyyy", locale: "en_US")
}
