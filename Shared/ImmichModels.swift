import Foundation

struct ImmichMapMarker: Codable, Identifiable, Equatable {
    let id: String
    let lat: Double
    let lon: Double
    var city: String? = nil
    var country: String? = nil
}

/// A generated memory such as "On this day", with its Assets.
struct ImmichMemory: Codable, Identifiable {
    struct Data: Codable { var year: Int? = nil }
    let id: String
    let type: String
    let memoryAt: String
    var data: Data? = nil
    let assets: [ImmichAsset]
}

struct ImmichAlbum: Codable, Identifiable {
    let id: String
    let albumName: String
    let assetCount: Int?
    var albumThumbnailAssetId: String? = nil
}

// Fields added after the first four are `var … = nil`: Codable still decodes them, the
// memberwise initializer keeps its original signature, and Asset metadata cached as JSON
// before they existed still decodes. Numbers are Double because older servers did not
// always send integers.
struct ImmichExif: Codable, Equatable {
    let fileSizeInByte: Int?
    let city: String?
    let state: String?
    let country: String?
    var exifImageWidth: Double? = nil
    var exifImageHeight: Double? = nil
    var orientation: String? = nil
    var make: String? = nil
    var model: String? = nil
    var lensModel: String? = nil
    var fNumber: Double? = nil
    var exposureTime: String? = nil
    var iso: Double? = nil
    var focalLength: Double? = nil
    var latitude: Double? = nil
    var longitude: Double? = nil
    var dateTimeOriginal: String? = nil
    var timeZone: String? = nil
    var description: String? = nil
}

/// An Immich tag. `value` is the full path ("People/Ila"); `name` its last part.
struct ImmichTag: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let value: String
    var parentId: String? = nil
    var color: String? = nil
}

struct ImmichPerson: Codable, Equatable {
    let id: String
    let name: String?        // "" or null for unnamed; filter on load
    let numberOfAssets: Int? // absent in some Immich versions
    let isHidden: Bool?      // nil treated as false
}

struct ImmichPeopleResponse: Codable {
    let people: [ImmichPerson]
    let total: Int?
    let visible: Int?
}

struct ImmichAsset: Codable, Identifiable, Equatable {
    let id: String
    let type: String              // IMAGE | VIDEO | AUDIO | OTHER
    let originalFileName: String
    let fileCreatedAt: String?
    let fileModifiedAt: String?
    let exifInfo: ImmichExif?
    // Optional additions; see ImmichExif.
    /// Capture time in the photographer's local time zone, used for day grouping.
    var localDateTime: String? = nil
    var isFavorite: Bool? = nil
    /// "timeline" | "archive" | "hidden" | "locked"
    var visibility: String? = nil
    /// Pixel size as displayed; only sent by newer servers, see `displayAspectRatio`.
    var width: Double? = nil
    var height: Double? = nil
    /// Only included by GET /assets/{id}.
    var people: [ImmichPerson]? = nil
    /// The motion part of a Live Photo, itself a hidden video Asset.
    var livePhotoVideoId: String? = nil
    /// Only included by GET /assets/{id}.
    var tags: [ImmichTag]? = nil

    /// Width / height as displayed, or nil when the server did not report a size.
    /// Falls back to EXIF dimensions, which are stored unrotated: EXIF orientations
    /// 5–8 turn the image a quarter, so width and height swap.
    var displayAspectRatio: Double? {
        if let width, let height, width > 0, height > 0 { return width / height }
        guard let w = exifInfo?.exifImageWidth, let h = exifInfo?.exifImageHeight,
              w > 0, h > 0 else { return nil }
        let quarterTurned = ["5", "6", "7", "8"].contains(exifInfo?.orientation ?? "")
        return quarterTurned ? h / w : w / h
    }
}

/// Entry from GET /api/timeline/buckets?size=MONTH
struct ImmichTimeBucket: Codable {
    let timeBucket: String        // ISO, e.g. "2024-03-01T00:00:00.000Z"
    let count: Int
}

/// Response of POST /api/search/metadata (only the fields we need).
struct ImmichSearchResponse: Codable {
    struct Assets: Codable {
        let items: [ImmichAsset]
        let nextPage: String?
        let total: Int?
    }
    let assets: Assets
}

/// A set of Assets the server's duplicate detection considers the same picture.
struct ImmichDuplicateGroup: Codable, Identifiable, Equatable {
    let duplicateId: String
    let assets: [ImmichAsset]
    var suggestedKeepAssetIds: [String]? = nil
    var id: String { duplicateId }
}
