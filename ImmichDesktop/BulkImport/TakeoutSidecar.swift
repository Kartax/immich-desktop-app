import Foundation

/// Google Takeout writes one JSON sidecar next to each media file, but names it by
/// rules that change with the export date and truncate long names. This type
/// generates every name a sidecar for a given media file may carry; callers look the
/// candidates up in the directory listing, so no file system access happens here.
enum TakeoutSidecar {
    /// Google cuts the sidecar's name (media name + `.supplemental-metadata`) to this
    /// many characters before appending `.json`.
    static let maxStemLength = 46
    static let supplementalSuffix = "supplemental-metadata"
    /// Edited copies (`IMG_1.jpg` -> `IMG_1-edited.jpg`) share the original's sidecar.
    static let editedMarkers = ["-edited", "-bearbeitet", "-modifié", "-modificato", "-editado", "-bewerkt"]

    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    private static let pairedImageExtensions = ["jpg", "jpeg", "heic", "png"]

    /// Sidecar file names for `media`, best match first.
    static func candidateNames(for media: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        func add(_ stem: String) {
            let name = stem + ".json"
            if seen.insert(name.lowercased()).inserted { result.append(name) }
        }

        for variant in variants(of: media) {
            for stem in stems(name: variant.name, suffix: variant.suffix) { add(stem) }
        }
        // A Live Photo's video has no sidecar of its own; it shares its still's.
        let (base, ext) = split(media)
        if videoExtensions.contains(ext.lowercased()), !base.isEmpty {
            for image in pairedImageExtensions {
                for stem in stems(name: base + "." + image, suffix: "") { add(stem) }
            }
        }
        return result
    }

    /// The first candidate that exists in `available` (lowercased name -> actual name).
    static func match(for media: String, in available: [String: String]) -> String? {
        for candidate in candidateNames(for: media) {
            if let actual = available[candidate.lowercased()] { return actual }
        }
        return nil
    }

    // MARK: - Name generation

    private struct Variant { let name: String; let suffix: String }

    /// The media name itself, then with Google's `(n)` moved behind the extension
    /// (`a(1).jpg` -> `a.jpg(1)`), then the same two for an edited copy's original.
    private static func variants(of media: String) -> [Variant] {
        var list: [Variant] = []
        func add(_ name: String) {
            list.append(Variant(name: name, suffix: ""))
            if let moved = movingCounter(in: name) {
                list.append(Variant(name: moved.name, suffix: moved.counter))
            }
        }
        add(media)
        if let original = removingEditedMarker(from: media) { add(original) }
        return list
    }

    /// `a(1).jpg` -> ("a.jpg", "(1)"). Nil when there is no counter.
    static func movingCounter(in name: String) -> (name: String, counter: String)? {
        let (base, ext) = split(name)
        guard base.hasSuffix(")"), let open = base.lastIndex(of: "(") else { return nil }
        let digits = base[base.index(after: open)..<base.index(before: base.endIndex)]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let core = String(base[..<open])
        guard !core.isEmpty else { return nil }
        return (ext.isEmpty ? core : core + "." + ext, "(" + digits + ")")
    }

    /// `IMG_1-edited.jpg` -> `IMG_1.jpg`; a counter stays where it was.
    static func removingEditedMarker(from name: String) -> String? {
        let moved = movingCounter(in: name)
        let (base, ext) = split(moved?.name ?? name)
        let counter = moved?.counter ?? ""
        let lowered = base.lowercased()
        for marker in editedMarkers where lowered.hasSuffix(marker) {
            let stripped = String(base.dropLast(marker.count))
            guard !stripped.isEmpty else { return nil }
            return ext.isEmpty ? stripped + counter : stripped + counter + "." + ext
        }
        return nil
    }

    private static func stems(name: String, suffix: String) -> [String] {
        var out = [name + suffix]
        let (base, ext) = split(name)
        let full = name + "." + supplementalSuffix
        // `.supplemental-metadata` and every truncation of it (`.suppl`, `.s`, ...).
        for length in stride(from: supplementalSuffix.count, through: 1, by: -1) {
            out.append(name + "." + supplementalSuffix.prefix(length) + suffix)
        }
        // Cut to the length limit, with the counter either inside or after the cut.
        if full.count > maxStemLength {
            out.append(String(full.prefix(maxStemLength)) + suffix)
            if !suffix.isEmpty { out.append(String((full + suffix).prefix(maxStemLength))) }
        }
        if name.count > maxStemLength { out.append(String(name.prefix(maxStemLength)) + suffix) }
        // The cut landed inside the extension: `IMG_1234.j.json` for `IMG_1234.jpg`.
        if ext.count > 1 {
            for length in stride(from: ext.count - 1, through: 1, by: -1) {
                out.append(base + "." + ext.prefix(length) + suffix)
            }
        }
        return out
    }

    private static func split(_ name: String) -> (base: String, ext: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }
}

/// The fields of a Takeout sidecar that Immich can use.
struct TakeoutMetadata: Equatable {
    var takenAt: Date?
    var latitude: Double?
    var longitude: Double?
    var description: String?
    var favorited = false
    var archived = false
    var trashed = false

    var hasLocation: Bool { latitude != nil && longitude != nil }
    /// Whether anything in here could still be missing from the uploaded asset.
    var hasPatchableFields: Bool { takenAt != nil || hasLocation || description != nil }

    init() {}

    init?(json data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let taken = root["photoTakenTime"] as? [String: Any], let seconds = Self.number(taken["timestamp"]),
           seconds > 0 {
            takenAt = Date(timeIntervalSince1970: seconds)
        }
        // geoData is Google's (possibly edited) position; geoDataExif is the file's own.
        for key in ["geoData", "geoDataExif"] {
            guard let geo = root[key] as? [String: Any],
                  let lat = Self.number(geo["latitude"]), let lon = Self.number(geo["longitude"]) else { continue }
            // 0,0 is Google's "no location"; out-of-range values are junk.
            guard !(lat == 0 && lon == 0), abs(lat) <= 90, abs(lon) <= 180 else { continue }
            latitude = lat
            longitude = lon
            break
        }
        let text = (root["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        description = (text?.isEmpty == false) ? text : nil
        favorited = root["favorited"] as? Bool ?? false
        archived = root["archived"] as? Bool ?? false
        trashed = root["trashed"] as? Bool ?? false
    }

    private static func number(_ value: Any?) -> Double? {
        if let string = value as? String { return Double(string) }
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }
}

/// Takeout album folders carry a `metadata.json` whose `title` is the album name.
/// Folders named "Photos from 2021" also have one, but they are not albums.
enum TakeoutAlbum {
    private static let yearFolderPrefixes = [
        "photos from", "fotos von", "photos de", "fotos de", "fotos del", "foto's uit", "foto's van",
        "foto da", "foto del", "foto di", "fotografie z", "zdjęcia z", "bilder fra", "bilder från", "fotos fra",
    ]

    static func isYearFolder(_ name: String) -> Bool {
        let lowered = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard lowered.count > 5, let year = Int(lowered.suffix(4)), (1900...2100).contains(year) else { return false }
        let head = lowered.dropLast(4).trimmingCharacters(in: .whitespaces)
        return yearFolderPrefixes.contains(head)
    }

    static func title(fromMetadata data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let title = (root["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return title
    }

    /// The album a folder stands for, or nil for year folders and untitled ones.
    static func albumName(title: String?, folderName: String) -> String? {
        guard let title, !title.isEmpty, !isYearFolder(title), !isYearFolder(folderName) else { return nil }
        return title
    }
}
