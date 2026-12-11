import SwiftUI
import MapKit

/// The viewer's right-hand info panel, like the Immich web app's: capture date,
/// file, camera, people and location. Shows the list's copy of the Asset at
/// once, then the full record (all exif and people) from GET /assets/{id}.
struct AssetInfoPanel: View {
    static let width: CGFloat = 360

    let asset: ImmichAsset
    let loader: ThumbnailLoader

    @State private var details: ImmichAsset?
    @State private var faces: [String: NSImage] = [:]

    private var shown: ImmichAsset { details ?? asset }
    private var exif: ImmichExif? { shown.exifInfo }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Info").font(.title3.weight(.semibold))
                if let text = exif?.description, !text.isEmpty {
                    Text(text).textSelection(.enabled)
                }
                if let date = AssetInfoFormat.captureDate(shown) {
                    row("calendar", date.day, date.time)
                }
                row("photo", shown.originalFileName, AssetInfoFormat.fileSummary(shown))
                if let camera = AssetInfoFormat.camera(exif) {
                    row("camera", camera, [exif?.lensModel, AssetInfoFormat.settings(exif)]
                        .compactMap { $0 }.joined(separator: "\n").nilIfEmpty)
                }
                if !people.isEmpty { peopleSection }
                if let tags = shown.tags, !tags.isEmpty {
                    row("tag", tags.map(\.value).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                        .joined(separator: ", "), nil)
                }
                if let place = AssetInfoFormat.place(exif) {
                    row("mappin.and.ellipse", place.title, place.subtitle)
                }
                if let lat = exif?.latitude, let lon = exif?.longitude {
                    map(CLLocationCoordinate2D(latitude: lat, longitude: lon))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: Self.width)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: asset.id) { await load() }
    }

    private var people: [ImmichPerson] {
        (shown.people ?? []).filter { !($0.name ?? "").isEmpty && $0.isHidden != true }
    }

    private func row(_ symbol: String, _ title: String, _ subtitle: String?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 20)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textSelection(.enabled)
                if let subtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var peopleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("People").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], alignment: .leading,
                      spacing: 10) {
                ForEach(people, id: \.id) { person in
                    VStack(spacing: 4) {
                        Group {
                            if let face = faces[person.id] {
                                Image(nsImage: face).resizable().scaledToFill()
                            } else {
                                Circle().fill(.quaternary)
                            }
                        }
                        .frame(width: 60, height: 60)
                        .clipShape(Circle())
                        Text(person.name ?? "")
                            .font(.caption)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private func map(_ coordinate: CLLocationCoordinate2D) -> some View {
        Map(initialPosition: .region(MKCoordinateRegion(
            center: coordinate, latitudinalMeters: 4000, longitudinalMeters: 4000))) {
            Marker("", coordinate: coordinate)
        }
        .frame(height: 220)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        // The initial position only applies once; a new Asset needs a new map.
        .id(asset.id)
    }

    private func load() async {
        details = nil
        faces = [:]
        guard let client = loader.client,
              let full = try? await client.asset(id: asset.id),
              !Task.isCancelled else { return }
        details = full
        for person in people {
            guard let face = try? await loader.personImage(for: person.id),
                  !Task.isCancelled else { continue }
            faces[person.id] = face
        }
    }
}

/// Text for the info panel. Pure, so the formats can be tested.
enum AssetInfoFormat {
    /// Day and time on the photographer's clock, with the exif time zone if known.
    static func captureDate(_ asset: ImmichAsset) -> (day: String, time: String)? {
        guard let text = asset.localDateTime ?? asset.exifInfo?.dateTimeOriginal ?? asset.fileCreatedAt,
              let date = parseISO(text) else { return nil }
        var time = timeFormatter.string(from: date)
        if let zone = asset.exifInfo?.timeZone, !zone.isEmpty { time += " · \(zone)" }
        return (dayFormatter.string(from: date), time)
    }

    /// "12.2 MP · 4032 × 3024 · 3.1 MB", leaving out what is unknown.
    static func fileSummary(_ asset: ImmichAsset) -> String? {
        var parts: [String] = []
        if let size = displaySize(asset) {
            let (w, h) = size
            let megapixels = w * h / 1_000_000
            if megapixels >= 0.1 { parts.append(String(format: "%.1f MP", megapixels)) }
            parts.append("\(Int(w)) × \(Int(h))")
        }
        if let bytes = asset.exifInfo?.fileSizeInByte, bytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func camera(_ exif: ImmichExif?) -> String? {
        let make = exif?.make?.trimmingCharacters(in: .whitespaces) ?? ""
        let model = exif?.model?.trimmingCharacters(in: .whitespaces) ?? ""
        if model.isEmpty { return make.nilIfEmpty }
        // Many cameras repeat the make in the model ("Canon" + "Canon EOS R5").
        if make.isEmpty || model.lowercased().hasPrefix(make.lowercased()) { return model }
        return "\(make) \(model)"
    }

    /// "ƒ/1.8 · 1/120 s · 24 mm · ISO 100", leaving out what is unknown.
    static func settings(_ exif: ImmichExif?) -> String? {
        guard let exif else { return nil }
        var parts: [String] = []
        if let f = exif.fNumber, f > 0 { parts.append("ƒ/\(trimmed(f))") }
        if let t = exif.exposureTime, !t.isEmpty { parts.append("\(t) s") }
        if let mm = exif.focalLength, mm > 0 { parts.append("\(trimmed(mm)) mm") }
        if let iso = exif.iso, iso > 0 { parts.append("ISO \(Int(iso))") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func place(_ exif: ImmichExif?) -> (title: String, subtitle: String?)? {
        let parts = [exif?.city, exif?.state, exif?.country].compactMap { $0?.nilIfEmpty }
        guard let first = parts.first else { return nil }
        let rest = parts.dropFirst().joined(separator: ", ")
        return (first, rest.nilIfEmpty)
    }

    private static func displaySize(_ asset: ImmichAsset) -> (Double, Double)? {
        if let w = asset.width, let h = asset.height, w > 0, h > 0 { return (w, h) }
        guard let w = asset.exifInfo?.exifImageWidth, let h = asset.exifInfo?.exifImageHeight,
              w > 0, h > 0 else { return nil }
        let quarterTurned = ["5", "6", "7", "8"].contains(asset.exifInfo?.orientation ?? "")
        return quarterTurned ? (h, w) : (w, h)
    }

    private static func trimmed(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    private static func parseISO(_ text: String) -> Date? {
        isoFractional.date(from: text) ?? isoPlain.date(from: text)
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    // `localDateTime` is wall-clock time serialized as UTC; format it in UTC.
    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = format
        return f
    }
    private static let dayFormatter = formatter("EEE, MMM d, yyyy")
    private static let timeFormatter = formatter("h:mm a")
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
