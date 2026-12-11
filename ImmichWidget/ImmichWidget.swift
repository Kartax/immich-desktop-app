import AppIntents
import os
import SwiftUI
import WidgetKit

private let widgetLog = Logger(subsystem: "org.kartax.ImmichDesktop", category: "Widget")

enum WidgetSourceAppEnum: String, AppEnum {
    case memories, favorites, recent
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Photos")
    static var caseDisplayRepresentations: [WidgetSourceAppEnum: DisplayRepresentation] = [
        .memories: "Memories", .favorites: "Favorites", .recent: "Recent",
    ]
}

struct PhotoWidgetConfiguration: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Immich Photos"
    static var description = IntentDescription("Choose which photos the widget shows.")

    @Parameter(title: "Photos", default: .memories)
    var source: WidgetSourceAppEnum
}

struct PhotoEntry: TimelineEntry {
    enum State { case photo, notConnected, empty, failed }

    let date: Date
    let state: State
    var image: Data? = nil
    var title: String? = nil
    var subtitle: String? = nil
    var assetID: String? = nil
}

struct PhotoProvider: AppIntentTimelineProvider {
    /// Photos per timeline; one is shown for each step.
    private static let photosPerTimeline = 6
    private static let step: TimeInterval = 30 * 60

    func placeholder(in context: Context) -> PhotoEntry {
        PhotoEntry(date: Date(), state: .empty)
    }

    func snapshot(for configuration: PhotoWidgetConfiguration, in context: Context) async -> PhotoEntry {
        await entries(for: configuration, in: context, count: 1).first
            ?? PhotoEntry(date: Date(), state: .empty)
    }

    func timeline(for configuration: PhotoWidgetConfiguration, in context: Context) async -> Timeline<PhotoEntry> {
        let entries = await entries(for: configuration, in: context, count: Self.photosPerTimeline)
        let next = (entries.last?.date ?? Date()).addingTimeInterval(Self.step)
        return Timeline(entries: entries, policy: .after(next))
    }

    private func entries(for configuration: PhotoWidgetConfiguration, in context: Context,
                         count: Int) async -> [PhotoEntry] {
        let now = Date()
        guard let client = ImmichClient() else { return [PhotoEntry(date: now, state: .notConnected)] }
        do {
            var pool = try await Self.pool(for: configuration.source, client: client, now: now)
            if pool.isEmpty, configuration.source == .memories {
                // No memory today: fall back to favorites rather than an empty widget.
                pool = try await Self.pool(for: .favorites, client: client, now: now)
            }
            let picks = WidgetPhotos.rotation(pool, count: count, now: now)
            guard !picks.isEmpty else { return [PhotoEntry(date: now, state: .empty)] }
            let maxPixel = Int(max(context.displaySize.width, context.displaySize.height) * 2)
            var entries: [PhotoEntry] = []
            for pick in picks {
                guard let data = try? await client.thumbnail(id: pick.assetID, size: .preview),
                      let image = WidgetPhotos.downscaledJPEG(data, maxPixel: max(maxPixel, 300))
                else { continue }
                entries.append(PhotoEntry(date: now.addingTimeInterval(Double(entries.count) * Self.step),
                                          state: .photo, image: image, title: pick.title,
                                          subtitle: pick.subtitle, assetID: pick.assetID))
            }
            return entries.isEmpty ? [PhotoEntry(date: now, state: .failed)] : entries
        } catch {
            widgetLog.error("Widget timeline failed: \(error.localizedDescription, privacy: .public)")
            return [PhotoEntry(date: now, state: .failed)]
        }
    }

    private static func pool(for source: WidgetSourceAppEnum, client: ImmichClient,
                             now: Date) async throws -> [WidgetPhotos.Pick] {
        switch source {
        case .memories:
            return WidgetPhotos.memoryPicks(try await client.memories(), now: now)
        case .favorites:
            let page = try await client.search(query: nil, filters: ["isFavorite": true, "type": "IMAGE"],
                                               page: 1, size: 200)
            return WidgetPhotos.picks(from: page.assets)
        case .recent:
            let page = try await client.search(query: nil, filters: ["type": "IMAGE"], page: 1, size: 60)
            return WidgetPhotos.picks(from: page.assets)
        }
    }
}

struct PhotoWidgetView: View {
    let entry: PhotoEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .containerBackground(for: .widget) { background }
            .widgetURL(entry.assetID.map(WidgetPhotos.url(forAsset:)))
    }

    @ViewBuilder private var background: some View {
        if let data = entry.image, let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFill()
        } else {
            Color(nsColor: .windowBackgroundColor)
        }
    }

    @ViewBuilder private var content: some View {
        switch entry.state {
        case .photo:
            VStack(alignment: .leading, spacing: 2) {
                Spacer()
                if let title = entry.title {
                    Text(title).font(family == .systemSmall ? .headline : .title3).bold()
                }
                if let subtitle = entry.subtitle {
                    Text(subtitle).font(.caption).lineLimit(1)
                }
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.6), radius: 3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        case .notConnected:
            message("Open Immich Desktop to connect to your server.")
        case .empty:
            message("No photos to show yet.")
        case .failed:
            message("Couldn't reach your Immich server.")
        }
    }

    private func message(_ text: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "camera.aperture").font(.title2)
            Text(text).font(.caption).multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
    }
}

struct PhotoWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "ImmichPhotos", intent: PhotoWidgetConfiguration.self,
                               provider: PhotoProvider()) { entry in
            PhotoWidgetView(entry: entry)
        }
        .configurationDisplayName("Immich Photos")
        .description("Memories from this day, your favorites or recent photos from Immich.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}

@main
struct ImmichWidgets: WidgetBundle {
    var body: some Widget {
        PhotoWidget()
    }
}
